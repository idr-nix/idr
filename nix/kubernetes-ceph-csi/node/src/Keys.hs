-- Whether Ceph accepts the CephX clients of a stage Secret. Kubelet stages
-- the volumes of a moved Pod with what the Secret holds now, so a worker
-- moves Pods for a replaced key only once Ceph accepts the new one. After a
-- leak, the publisher may write that key before the storage role gives it to
-- Ceph.
module Keys (Ceph, clients, verify) where

import Data.Aeson (FromJSON, eitherDecodeStrict')
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.File (readOptionalFile)
import System.Exit (ExitCode (ExitSuccess))
import System.Process (CreateProcess (close_fds, env), proc, readCreateProcessWithExitCode)
import System.Timeout (timeout)

-- Rados, and the files that the chart gives its node plugin: ceph.conf and
-- config.json with the monitors of each cluster.
data Ceph = Ceph {program, conf, clusters :: FilePath} deriving (Generic, FromJSON)

data Cluster = Cluster {clusterID :: Text, monitors :: [Text]} deriving (Generic, FromJSON)

-- The clients that Ceph CSI takes from a Secret's decoded data. Ceph CSI
-- hands a key to Ceph in a file, and Ceph ignores its line breaks: a key
-- that ceph-authtool printed ends with one.
clients :: Map Text ByteString -> [(Text, ByteString)]
clients fields =
  [ (T.decodeUtf8Lenient name, BC.filter (/= '\n') key)
  | (user, secret) <- [("userID", "userKey"), ("adminID", "adminKey")],
    Just name <- [M.lookup user fields],
    Just key <- [M.lookup secret fields]
  ]

-- Signs in to the cluster's monitors with each client and reads the OSD map,
-- as a kernel client does before it mounts. Left with the reason while Ceph
-- does not accept one of them, or cannot be asked.
verify :: Ceph -> Text -> [(Text, ByteString)] -> IO (Either String ())
verify ceph cluster found = do
  known <- maybe (Left "missing") eitherDecodeStrict' <$> readOptionalFile ceph.clusters :: IO (Either String [Cluster])
  case [c.monitors | Right listed <- [known], c <- listed, c.clusterID == cluster] of
    _ | null found -> pure (Left "The Secret holds no CephX client")
    monitors@(_ : _) : _ -> foldr (\client next -> signIn monitors client >>= either (pure . Left) (const next)) (pure (Right ())) found
    _ -> pure (Left ("The driver's configuration lists no monitors for the cluster " ++ T.unpack cluster))
  where
    signIn monitors (name, key)
      | BC.null key || not (BC.all (`BC.elem` "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=") key) =
          pure (Left ("Invalid key for the CephX client " ++ T.unpack name))
      | otherwise = do
          let arguments =
                -- Only the Secret's key, none of the machine's keyrings.
                ["-c", ceph.conf, "-m", T.unpack (T.intercalate "," monitors), "--id", T.unpack name, "--keyring=", "--no-mon-config"]
                  ++ ["--client-mount-timeout=10", "--rados-mon-op-timeout=10", "lspools"]
              -- The key reaches rados in its environment, which other users of
              -- the machine cannot read, as they could its arguments. Ceph
              -- splits the variable at spaces, which a valid key has none of.
              spec = (proc ceph.program arguments) {env = Just [("CEPH_ARGS", "--key " ++ BC.unpack key)], close_fds = True}
          timeout 60000000 (readCreateProcessWithExitCode spec "") >>= \case
            Just (ExitSuccess, _, _) -> pure (Right ())
            Just (status, _, errors) -> pure (Left (T.unpack name ++ ": " ++ summary status errors))
            Nothing -> pure (Left (T.unpack name ++ ": no answer in time"))
    -- Rados ends with a line of its own after the library's, which carry times.
    summary status errors = case filter (not . null) (lines errors) of
      [] -> "rados failed with " ++ show status
      written -> last written
