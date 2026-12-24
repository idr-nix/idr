-- What the program writes for Valkey and Sentinel: configuration lines with
-- the secrets' contents, and ACL files in which passwords appear as hashes
-- only. Each file is replaced at once and only the units' user reads it.
module IDR.Valkey.Render
  ( quote,
    line,
    renderDirectives,
    liveSettings,
    readSecret,
    Passwords,
    readPasswords,
    passwordsOf,
    firstPassword,
    hashPassword,
    newLocalPassword,
    readLocalPassword,
    prepared,
    exporterLogin,
    writePrivate,
    serverAcl,
    sentinelAcl,
    sentinelAclPath,
  )
where

import Control.Exception (throwIO)
import Control.Monad (when)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.Random (getRandomBytes)
import Data.Aeson (eitherDecodeStrict')
import Data.ByteArray qualified as BA
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (partition)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Valkey.Declaration
import IDR.Valkey.Resp (ValkeyError (..))
import System.Directory (doesFileExist)
import System.FilePath ((</>))

-- One argument as Valkey's configuration parser reads it, in double quotes.
quote :: ByteString -> ByteString
quote t = "\"" <> BS.concatMap escape t <> "\""
  where
    escape c
      | c == 92 || c == 34 = BS.pack [92, c]
      | otherwise = BS.singleton c

line :: [ByteString] -> ByteString
line ws = BS.intercalate " " ws <> "\n"

-- Directives as configuration lines, those that include files first, so
-- that the directives after them override what the files say.
renderDirectives :: [Directive] -> IO ByteString
renderDirectives directives = BS.concat <$> mapM render (includes ++ others)
  where
    (includes, others) = partition (\d -> d.name == "include") directives
    render d = line . (TE.encodeUtf8 d.name :) . map quote <$> arguments d

-- The declared directives that the server takes while it runs, as one
-- CONFIG SET takes them: a name and the arguments of all its lines.
liveSettings :: Declaration -> IO [(ByteString, ByteString)]
liveSettings d = mapM (\name -> (TE.encodeUtf8 name,) . BS.intercalate " " . concat <$> mapM arguments [x | x <- d.directives, x.name == name]) d.live

-- A directive's arguments, with the secrets' contents.
arguments :: Directive -> IO [ByteString]
arguments d = mapM argument d.arguments
  where
    argument (Text t) = pure (TE.encodeUtf8 t)
    argument (Path p) = pure (BC.pack p)
    argument (Content p) = do
      value <- readSecret p
      when (BC.any (`elem` ("\r\n\0" :: String)) value) $
        throwIO (ValkeyError ("the secret " <> p <> " is more than one line"))
      pure value

-- A secret's content without its trailing line breaks.
readSecret :: FilePath -> IO ByteString
readSecret path = BC.dropWhileEnd (`elem` ("\r\n" :: String)) <$> BS.readFile path

-- Every password by its key, as the module gathers them in one secret.
type Passwords = M.Map Text ByteString

readPasswords :: Declaration -> IO Passwords
readPasswords d = case d.passwords of
  Nothing -> pure M.empty
  Just file -> do
    bytes <- BS.readFile file
    values <- either (throwIO . ValkeyError . ((file <> ": ") <>)) pure (eitherDecodeStrict' bytes)
    pure (M.map (BC.dropWhileEnd (`elem` ("\r\n" :: String)) . TE.encodeUtf8) values)

passwordsOf :: Passwords -> [Text] -> IO [ByteString]
passwordsOf passwords = mapM (\key -> maybe (throwIO (ValkeyError ("no password " <> T.unpack key <> " yet"))) pure (M.lookup key passwords))

firstPassword :: Passwords -> [Text] -> IO ByteString
firstPassword passwords keys =
  passwordsOf passwords (take 1 keys) >>= \case
    (password : _) -> pure password
    [] -> throwIO (ValkeyError "no password declared")

-- As the ACL's `#<hash>` takes it.
hashPassword :: ByteString -> ByteString
hashPassword password = convertToBase Base16 (BA.convert (hash password :: Digest SHA256) :: ByteString)

-- The local administrator's password, new at each start of a unit, for the
-- program and for operators on the machine.
newLocalPassword :: FilePath -> IO ByteString
newLocalPassword directory = do
  password <- newPassword
  writePrivate (directory </> "local-password") password
  pure password

newPassword :: IO ByteString
newPassword = convertToBase Base16 <$> (getRandomBytes 32 :: IO ByteString)

readLocalPassword :: FilePath -> IO ByteString
readLocalPassword directory = readSecret (directory </> "local-password")

-- Whether the unit with this runtime directory has ended its wait for peers.
prepared :: FilePath -> IO Bool
prepared directory = doesFileExist (directory </> "local-password")

-- The exporter's password at the server or the Sentinel whose runtime
-- directory this is, if the service has exporters: in the environment file
-- that the exporter's unit reads at its start, new with the directory at
-- each start of the unit that the exporter is bound to.
exporterLogin :: Declaration -> FilePath -> IO (Maybe ByteString)
exporterLogin d directory = traverse (const login) d.exporter
  where
    file = directory </> "exporter.env"
    login =
      ((>>= BS.stripPrefix "REDIS_PASSWORD=") <$> readOptionalFile file) >>= \case
        Just kept -> pure (BC.takeWhile (/= '\n') kept)
        Nothing -> do
          password <- newPassword
          writePrivate file ("REDIS_PASSWORD=" <> password <> "\n")
          pure password

writePrivate :: FilePath -> ByteString -> IO ()
writePrivate path bytes = privateFile path >>= \file -> write Atomic (Just 0o600) file bytes

-- A user from nothing: its passwords as hashes, then its rules, which may
-- still turn it off.
user :: ByteString -> [ByteString] -> [ByteString] -> ByteString
user name passwords rules = line (["user", name, "reset"] ++ map (("#" <>) . hashPassword) passwords ++ rules)

administrator :: ByteString -> ByteString -> ByteString
administrator name password = user name [password] ["on", "~*", "&*", "+@all"]

exporterUser :: (Exporter -> [Text]) -> Declaration -> Maybe ByteString -> [ByteString]
exporterUser rulesOf d metrics = [user "idr-metrics" [password] (map TE.encodeUtf8 (rulesOf e)) | Just e <- [d.exporter], Just password <- [metrics]]

-- The server's users: `default`, which cannot log in unless a client
-- configures it (a file without it would give Valkey's unrestricted one),
-- the module's own and the clients.
serverAcl :: Passwords -> Declaration -> ByteString -> Maybe ByteString -> IO ByteString
serverAcl passwords d local metrics = do
  members <- passwordsOf passwords d.members
  clients <- mapM (\(name, c) -> (\ps -> user (TE.encodeUtf8 name) ps (map TE.encodeUtf8 c.rules)) <$> passwordsOf passwords c.passwords) (M.toList d.clients)
  pure $
    BS.concat
      ( [line ["user", "default", "reset"] | not (M.member "default" d.clients)]
          ++ [administrator "idr-local" local]
          ++ exporterUser (.rules) d metrics
          ++ [user "idr" members ["on", "~*", "&*", "+@all"] | not (null members)]
          ++ clients
      )

-- The Sentinel's users: anyone may find the primary, as at Sentinel's
-- default user, and so may the clients with their own logins, which some
-- client libraries use at the Sentinels too. Only the members' `idr` and
-- the local administrator may change anything.
sentinelAcl :: Passwords -> Declaration -> ByteString -> Maybe ByteString -> IO ByteString
sentinelAcl all' d local metrics = do
  passwords <- passwordsOf all' d.members
  clients <- mapM (\(name, c) -> (\ps -> user (TE.encodeUtf8 name) ps discovery) <$> passwordsOf all' c.passwords) (M.toList (M.delete "default" d.clients))
  pure $
    BS.concat
      ( [ line (["user", "default", "reset", "nopass"] ++ discovery),
          user "idr" passwords ["on", "~*", "&*", "+@all"],
          administrator "idr-local" local
        ]
          ++ exporterUser (.sentinelRules) d metrics
          ++ clients
      )
  where
    discovery =
      ["on", "&*", "-@all"]
        ++ map
          ("+" <>)
          ( ["ping", "auth", "hello", "client|setname", "client|setinfo", "role", "subscribe", "psubscribe", "unsubscribe", "punsubscribe"]
              ++ map ("sentinel|" <>) ["get-primary-addr-by-name", "get-master-addr-by-name", "primary", "master", "primaries", "masters", "replicas", "slaves", "sentinels", "myid"]
          )

-- In the state directory, which both units may write: the server's reload
-- writes it too.
sentinelAclPath :: Declaration -> FilePath
sentinelAclPath d = d.paths.state </> "sentinel-users.acl"
