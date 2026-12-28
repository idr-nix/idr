{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Only the enrollment supplies an etcd identity and namespace. A signed
-- declaration can select complete service prefixes within that namespace.
module Policy
  ( Enrollment (..),
    Signer (..),
    Grant (..),
    verify,
    floorFor,
    accept,
    requestKey,
    servicePrefix,
  )
where

import Control.Monad (guard)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.Aeson qualified as JSON
import Data.Aeson.Decoding.ByteString (bsToTokens)
import Data.Aeson.Decoding.Tokens (Number (..), TkArray (..), TkRecord (..), Tokens (..))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Object, Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as Base64
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Mesh.Identity qualified as Mesh
import MAlonzo.Code.ForeignAccessPolicy qualified as Decision
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), withBinaryFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (CreateProcess (..), StdStream (NoStream, UseHandle), proc, waitForProcess, withCreateProcess)
import Prelude hiding (reads)

data Signer = Signer {key :: Text, expires :: Maybe Integer} deriving (Eq)

data Enrollment = Enrollment
  { cluster :: Text,
    ipv6Prefix :: Text,
    machine :: Text,
    user :: Text,
    keys :: [Signer],
    reset :: Maybe Text,
    allowRollback :: Bool,
    minimumGeneration :: Integer
  }
  deriving (Eq)

instance FromJSON Signer where
  parseJSON = withObject "mesh signer" $ \o -> do
    raw <- o .: "key"
    -- Never pass options, wildcards, principals or additional lines from
    -- a public key's comment to OpenSSH's allowed-signers parser.
    case T.words raw of
      "ssh-ed25519" : blob : _
        | Right _ <- Base64.decode (TE.encodeUtf8 blob) ->
            Signer ("ssh-ed25519 " <> blob) <$> o .: "until"
      _ -> fail "Expected an Ed25519 mesh signer"

instance FromJSON Enrollment where
  parseJSON = withObject "mesh enrollment" $ \o -> do
    prefix <- o .: "ipv6Prefix"
    host <- o .: "machine"
    account <- o .: "user"
    trusted <- o .: "keys"
    minimumAllowed <- o .: "minimumGeneration"
    guard (Mesh.lowerHex 12 host && not (T.null account) && account /= "root")
    guard (not (null trusted) && minimumAllowed >= 0)
    Enrollment
      <$> o .: "cluster"
      <*> pure (Mesh.meshPrefixText prefix)
      <*> pure host
      <*> pure account
      <*> pure trusted
      <*> o .: "reset"
      <*> o .: "allowRollback"
      <*> pure minimumAllowed

requestKey :: Enrollment -> Text
requestKey e = "/idr/mesh/" <> e.ipv6Prefix <> "/access/" <> e.machine <> "/request"

servicePrefix :: Enrollment -> Text
servicePrefix e = "/idr/mesh/" <> e.ipv6Prefix <> "/services/"

data Grant = Grant {generation :: Integer, writes :: Set Text, reads :: Set Text}
  deriving (Eq, Show)

permissions :: Integer -> Object -> Parser Grant
permissions number o = do
  write <- services =<< o .: "write"
  observe <- services =<< o .: "read"
  guard (number > 0 && S.disjoint write observe)
  pure (Grant number write observe)
  where
    services names = do
      let unique = S.fromList (map Mesh.serviceIdText names)
      guard (length names == S.size unique)
      pure unique

instance ToJSON Grant where
  toJSON g = object ["generation" .= g.generation, "write" .= g.writes, "read" .= g.reads]

instance FromJSON Grant where
  parseJSON = withObject "accepted grant" $ \o -> do
    guard (KM.size o == 3)
    generation' <- o .: "generation"
    permissions generation' o

-- Aeson normally keeps the first occurrence of a repeated field. Reject
-- ambiguous objects, including escaped spellings of the same key, before
-- conversion. This format only contains strings, integers and lists of IDs.
document :: ByteString -> Maybe Object
document raw = do
  TkRecordOpen fields <- pure (bsToTokens raw)
  _ <- record True S.empty fields
  JSON.decodeStrict raw
  where
    record :: Bool -> Set JSON.Key -> TkRecord k e -> Maybe k
    record _ _ (TkRecordEnd end) = Just end
    record nested seen (TkPair label value) | S.notMember label seen = do
      rest <- case value of
        TkNumber (NumInteger _) more -> Just more
        TkText _ more -> Just more
        TkArrayOpen items -> array items
        TkRecordOpen sub | nested -> record False S.empty sub
        _ -> Nothing
      record nested (S.insert label seen) rest
    record _ _ _ = Nothing
    array (TkItem (TkText _ more)) = array more
    array (TkArrayEnd end) = Just end
    array _ = Nothing

envelope :: Object -> Parser (ByteString, ByteString)
envelope o = do
  guard (KM.size o == 3)
  version <- o .: "version"
  guard (version == (1 :: Integer))
  body <- o .: "payload"
  sig <- o .: "signature"
  -- ssh-keygen accepts trailing material after the first signature.
  guard ("-----END SSH SIGNATURE-----" `T.isSuffixOf` T.stripEnd sig)
  pure (TE.encodeUtf8 body, TE.encodeUtf8 sig)

payload :: Enrollment -> Object -> Parser Grant
payload e o = do
  guard (KM.size o == 3)
  version <- o .: "version"
  guard (version == (1 :: Integer))
  g <- o .: "grant"
  guard (KM.size g == 6)
  let bound label expected = (g .: label) >>= guard . (== expected)
  bound "cluster" e.cluster
  bound "machine" e.machine
  bound "ipv6Prefix" e.ipv6Prefix
  bound "user" e.user
  generation' <- o .: "generation"
  permissions generation' g

verify :: Enrollment -> ByteString -> IO (Either String Grant)
verify e raw = case document raw >>= parseMaybe envelope of
  Nothing -> pure (Left "invalid declaration envelope")
  Just (body, sig) -> do
    now <- floor <$> getPOSIXTime
    let trusted = ["mesh " <> k.key | k <- e.keys, maybe True (> now) k.expires]
    valid <-
      if null trusted
        then pure False
        else withSystemTempDirectory "idr-access" $ \dir -> do
          let signers = dir </> "trusted"
              signature = dir </> "signature"
              message = dir </> "payload"
              options = ["-Y", "verify", "-f", signers, "-I", "mesh", "-n", "idr-mesh-access-v1", "-s", signature]
          BS.writeFile signers (TE.encodeUtf8 (T.unlines trusted))
          BS.writeFile signature sig
          BS.writeFile message body
          withBinaryFile message ReadMode $ \input ->
            withCreateProcess ((proc "ssh-keygen" options) {std_in = UseHandle input, std_out = NoStream, std_err = NoStream}) $ \_ _ _ p ->
              (== ExitSuccess) <$> waitForProcess p
    pure $
      if valid
        then maybe (Left "invalid declaration or enrollment mismatch") Right (document body >>= parseMaybe (payload e))
        else Left "untrusted declaration signature"

floorFor :: Enrollment -> Integer -> Maybe Grant -> Integer
floorFor e saved old = Decision.floorFor e.allowRollback saved e.minimumGeneration (maybe 0 generation old)

accept :: Enrollment -> Integer -> Maybe Grant -> Grant -> Bool
accept e saved old g =
  Decision.accept (floorFor e saved old) (maybe 0 generation old) g.generation (old == Just g)
