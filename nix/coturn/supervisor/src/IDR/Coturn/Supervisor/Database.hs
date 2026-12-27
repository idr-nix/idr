-- The gateway's user database: coturn's SQLite schema with the rows that the
-- settings declare, replaced in one transaction. Generations read it for
-- each request, so a change applies to all of them at once.
module IDR.Coturn.Supervisor.Database
  ( script,
    applyScript,
  )
where

import Control.Monad (forM)
import Crypto.Hash (Digest, MD5, hash)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import IDR.Common.Log (trySync)
import IDR.Common.Process (filterBytes)
import IDR.Coturn.Supervisor.Base
import IDR.Coturn.Supervisor.Settings
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

-- The SQL that makes the database hold what the settings declare, or why
-- it cannot: a secret that is missing or has a line break. A user without a
-- password is left out: coturn would take the empty one.
script :: Paths -> Gateway -> Database -> IO (Either String Text)
script at gateway declared = do
  schemaText <- TE.decodeUtf8With lenientDecode <$> BS.readFile (schema gateway)
  named <- forM (secretsOf declared) $ \name -> do
    content <- trySync (BS.readFile (secretsDirectory at </> T.unpack name))
    pure $ case content of
      Right bytes
        | let value = stripLineEnd (TE.decodeUtf8With lenientDecode bytes),
          not (T.any (`elem` ['\n', '\r']) value) ->
            Right (name, value)
      Right _ -> Left ("the secret " ++ T.unpack name ++ " has a line break")
      Left _ -> Left ("the secret " ++ T.unpack name ++ " is missing")
  pure $ do
    values <- sequence named
    let secret name = maybe "" id (lookup name values)
        -- Two secrets of a realm have the same content while one is rotated.
        rows table columns entries = ["DELETE FROM " <> table <> ";"] ++ ["INSERT OR IGNORE INTO " <> table <> " (" <> T.intercalate ", " columns <> ") VALUES (" <> T.intercalate ", " entry <> ");" | entry <- entries]
    pure . T.unlines $
      -- The schema of this coturn, for tables that the file lacks.
      [T.replace "CREATE TABLE " "CREATE TABLE IF NOT EXISTS " schemaText, "BEGIN IMMEDIATE;"]
        -- Before a first rotation and after expiry, previous equals current.
        ++ rows "turn_secret" ["realm", "value"] (Set.toList (Set.fromList [[quote (secretRealm entry), quote (secret (realmSecret entry))] | entry <- secrets declared]))
        ++ rows "turnusers_lt" ["realm", "name", "hmackey"] [[quote (userRealm user), quote (userName user), quote (hmacKey user (secret (userSecret user)))] | user <- users declared, not (T.null (secret (userSecret user)))]
        ++ rows "turn_realm_option" ["realm", "opt", "value"] [[quote (optionRealm option), quote (optionName option), quote (T.pack (show (optionValue option)))] | option <- realmOptions declared]
        ++ rows "allowed_peer_ip" ["realm", "ip_range"] [[quote (rangeRealm entry), quote (range entry)] | entry <- allowedPeerIps declared]
        ++ rows "denied_peer_ip" ["realm", "ip_range"] [[quote (rangeRealm entry), quote (range entry)] | entry <- deniedPeerIps declared]
        ++ rows "turn_origin_to_realm" ["origin", "realm"] [[quote (origin entry), quote (originRealm entry)] | entry <- origins declared]
        ++ rows "oauth_key" ["kid", "ikm_key", "timestamp", "lifetime", "as_rs_alg", "realm"] [[quote (kid key), quote (secret (keySecret key)), T.pack (show (keyTimestamp key)), T.pack (show (keyLifetime key)), quote (algorithm key), quote (keyRealm key)] | key <- oauthKeys declared]
        ++ ["COMMIT;"]
  where
    secretsOf found = map realmSecret (secrets found) ++ map userSecret (users found) ++ map keySecret (oauthKeys found)

-- A long-term user's key, as coturn keeps it: the hexadecimal MD5 of
-- "<name>:<realm>:<password>" (RFC 5389).
hmacKey :: User -> Text -> Text
hmacKey user password = T.pack (show (hash (TE.encodeUtf8 (userName user <> ":" <> userRealm user <> ":" <> password)) :: Digest MD5))

-- An SQL string.
quote :: Text -> Text
quote value = "'" <> T.replace "'" "''" value <> "'"

-- Runs the script on the database, which WAL lets generations read
-- meanwhile. The script goes on the input, never on a command line.
applyScript :: Gateway -> Text -> IO (Either String ())
applyScript gateway text = do
  (status, _, errors) <- filterBytes "sqlite3" ["-bail", "-batch", databaseFile gateway] (TE.encodeUtf8 ("PRAGMA journal_mode=WAL;\n" <> text))
  pure $
    if status == ExitSuccess
      then Right ()
      else Left ("the user database was not updated: " ++ trim (BC.unpack errors))
