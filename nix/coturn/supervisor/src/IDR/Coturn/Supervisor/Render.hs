-- A generation's turnserver.conf: the gateway's settings, with the secrets
-- that they name, and what the gateway sets itself: the addresses, the slot's
-- ports, the logs and the Prometheus exporter.
module IDR.Coturn.Supervisor.Render
  ( render,
    fingerprint,
    filesFingerprint,
  )
where

import Control.Monad (forM)
import Data.ByteString qualified as BS
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import IDR.Common.Log (trySync)
import IDR.Coturn.Supervisor.Base
import IDR.Coturn.Supervisor.Network (Addresses (..), linkAddress, listenerAddresses)
import IDR.Coturn.Supervisor.Settings
import System.FilePath ((</>))

-- Settings that the gateway gives each generation itself.
ownKeys :: [Text]
ownKeys = ["listening-port", "tls-listening-port"]

render :: Paths -> Gateway -> Addresses -> Slot -> IO (Either String Text)
render _ gateway addresses _ | privateAt addresses /= privateAddresses gateway = pure (Left "waiting for the configured private addresses")
render _ gateway addresses _ | (relay gateway == Internet || public gateway) && null (linkAddress addresses) = pure (Left "waiting for a published address")
render at gateway addresses slot = do
  given <- forM (filter ((`notElem` ownKeys) . keyOf) (lines' gateway)) $ \case
    Flag key -> pure (Right key)
    Value key value -> pure (one key value)
    SecretPath key name -> pure (Right (key <> "=" <> T.pack (secretsDirectory at </> T.unpack name)))
    SecretText key name -> do
      content <- trySync (BS.readFile (secretsDirectory at </> T.unpack name))
      pure $ case content of
        Right bytes -> one key (stripLineEnd (TE.decodeUtf8With lenientDecode bytes))
        Left _ -> Left ("the secret of " ++ T.unpack key ++ " is missing")
  pure (T.unlines . (++ own) <$> sequence given)
  where
    one key value
      | T.any (`elem` ['\n', '\r']) value = Left ("the value of " ++ T.unpack key ++ " has a line break")
      | key `elem` ["user", "static-auth-secret"] && T.null (T.strip value) = Left ("the value of " ++ T.unpack key ++ " is empty")
      -- coturn logs a line that ends so, with its value.
      | ";" `T.isSuffixOf` value = Left ("the value of " ++ T.unpack key ++ " ends with a semicolon, which coturn does not take")
      | otherwise = Right (key <> "=" <> value)
    keyOf = \case
      Flag key -> key
      Value key _ -> key
      SecretPath key _ -> key
      SecretText key _ -> key
    port' = T.pack . show . slotPort (slotPorts gateway) slot
    relays = case relay gateway of
      Internet -> linkAddress addresses
      Mesh -> maybeToList (meshAddress addresses)
      Private -> privateAt addresses
      Local -> maybeToList (relayAt addresses)
    external =
      if relay gateway == Internet
        then [public' <> "/" <> private | (Just public', Just private) <- [(public4 addresses, link4 addresses), (public6 addresses, link6 addresses)]]
        else []
    own =
      ["listening-port=" <> port' Listening, "tls-listening-port=" <> port' TlsListening]
        ++ map ("listening-ip=" <>) (listenerAddresses gateway (meshAddress addresses) (linkAddress addresses))
        ++ map ("relay-ip=" <>) relays
        ++ map ("external-ip=" <>) external
        ++ (if relay gateway == Local then map ("allowed-peer-ip=" <>) relays else [])
        ++ ["prometheus", "prometheus-address=127.0.0.1", "prometheus-port=" <> port' Prometheus]
        ++ (if cli gateway then ["cli-ip=127.0.0.1", "cli-port=" <> port' Cli] else [])
        ++ ["pidfile=" <> T.pack (slotDirectory at slot </> "turnserver.pid"), "log-file=stdout", "simple-log"]
        ++ maybe [] (const ["userdb=" <> T.pack (databaseFile gateway)]) (database gateway)

-- What a generation is started with, the same in every slot: a new
-- generation replaces the current one when it changes.
fingerprint :: Paths -> Gateway -> Addresses -> IO (Either String Text)
fingerprint at gateway addresses = fmap (\text -> sha256 (TE.encodeUtf8 (T.pack (turnserver gateway) <> "\n" <> text))) <$> render at gateway addresses (Slot 0)

-- The contents of the files that generations read again on SIGUSR2.
filesFingerprint :: Paths -> Gateway -> IO Text
filesFingerprint at gateway = do
  let named = [secretsDirectory at </> T.unpack name | SecretPath _ name <- lines' gateway] ++ files gateway
  contents <- forM named $ \file -> either (const "") id <$> trySync (BS.readFile file)
  pure (sha256 (BS.concat [TE.encodeUtf8 (T.pack file) <> "\0" <> sha <> "\0" | (file, content) <- zip named contents, let sha = TE.encodeUtf8 (sha256 content)]))
