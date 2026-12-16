{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

module Protocol where

import Control.Monad (unless)
import Crypto.Random (getRandomBytes)
import Data.Aeson
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAlphaNum, isAscii)
import Data.List.NonEmpty (NonEmpty)
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Kubernetes.Client qualified as Kube
import System.Timeout (timeout)

data Binding = Binding {version :: Int, cluster, nodeName, nodeUID, publicKey :: Text} deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- With volumes, by their PersistentVolume names, the turn moves only the Pods
-- that use them, so that the worker stages them again, and the kubelet keeps
-- running.
data Ticket = Ticket {bindings :: NonEmpty Binding, operation, revision :: Text, volumes :: Maybe (NonEmpty Text)} deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- Park leaves the turn of stopped workers to others while their Nodes stay
-- closed, and Reclaim takes it back for their return.
data Action = Admit | Certify | Probe | Resolve | Begin | Step | Withdraw | Confirm | Restore | Undo | Finish | Cancel | Retire | Park | Reclaim deriving (Eq, Generic, FromJSON, ToJSON)

-- What a worker found out about itself just now.
data Claim = Supports Text | Lacks | Undetermined deriving (Eq, Generic, FromJSON, ToJSON)

-- By Node name and capability.
type Claims = Map Text (Map Text Claim)

data Request = Request {ticket :: Ticket, action :: Action, checkedProviders :: Maybe [ProviderProof], claims :: Claims} deriving (Eq, Generic, FromJSON, ToJSON)

data ProviderProof = ProviderProof Text Text [Text] [Text] deriving (Show, Eq, Generic, FromJSON, ToJSON)

-- Stale names a turn of the asking workers that their machine no longer
-- knows, and whether the turn had stopped them.
data Reply = Offer Text | Busy | Refused String | Held | Waiting String | Collect [(Text, Text, Text, Text)] Reply | CheckDaemons [Text] | CheckProviders [ProviderProof] | Empty | Done | Fault String | Stale Ticket Bool deriving (Show, Generic, FromJSON, ToJSON)

-- The answer while the controller, or the API that it needs, is away. The
-- first requests come before a turn, and the worker repeats them for as long
-- as it can wait for one.
unavailable :: Action -> String -> Reply
unavailable action = if action `elem` [Admit, Certify, Probe] then Waiting else Fault

data Provider = Provider {kind, serviceAccount :: Text, driver :: Maybe Text, deviceResources :: [Text], hostPaths :: Map Text Text} deriving (Eq, Generic, FromJSON, ToJSON)

-- The settings, and the API client made from them. API paths go below the
-- prefix. managedDaemonSets maps each DaemonSet to the host paths that it
-- may leave on a worker.
data ServerOf c = Server {maxConcurrentTurns :: Int, metrics :: Maybe FilePath, probe :: Text, kubevirtNamespaces :: [Text], managedInfrastructure :: Map Text Provider, port :: Int, cert, key :: FilePath, bindingCommand, apiServers :: [String], apiHost, apiName :: String, apiPort :: Int, managedDaemonSets :: Map Text (Map Text Text), storageClasses :: Map Text Text, capabilities :: [Text], ephemeralDrivers :: Map Text Text, endpoint :: Kube.Endpoint, prefix :: Text, kube :: c} deriving (Generic)

instance FromJSON (ServerOf ())

type Server = ServerOf Kube.Client

data Client = Client {host :: String, port :: Int, caFile :: FilePath, signDrain :: [String]} deriving (Generic, FromJSON)

-- The unit that writes to `passed` which version of kubelet can start.
data VersionCheck = VersionCheck {unit :: String, passed :: FilePath} deriving (Generic, FromJSON)

data Worker = Worker {name :: String, identityFile, bindingFile :: FilePath, runtimeFile :: Maybe FilePath, readyCheck :: [String], runtimeUnit, runtimeSocket, cniUnit, cniLifetime, kubeletUnit :: String, timeoutSeconds, shutdownWaitSeconds :: Int, wait :: Bool, waitSeconds :: Maybe Int, capabilities :: Map Text [String], releaseChecks, restageChecks :: [[String]], bundle :: Maybe FilePath, versionCheck :: Maybe VersionCheck, client :: Maybe Client, staticPods :: Bool} deriving (Generic, FromJSON)

bytes :: (ToJSON a) => a -> B.ByteString
bytes = BL.toStrict . encode

decodeIO :: (FromJSON a) => B.ByteString -> IO a
decodeIO = either fail pure . eitherDecodeStrict'

load :: (FromJSON a) => FilePath -> IO a
load path = B.readFile path >>= decodeIO

-- A suffix which NodeRestriction denies to kubelets.
capabilityLabel :: Text -> Text
capabilityLabel name = protectedPrefix <> name

protectedPrefix, userNamespaces :: Text
protectedPrefix = "idr.io.node-restriction.kubernetes.io/"
userNamespaces = "user-namespaces"

validCapability :: Text -> Bool
validCapability v = not (T.null v) && T.length v <= 63 && all edge [T.head v, T.last v] && T.all (\c -> edge c || c `elem` ("-_." :: String)) v
  where
    edge c = isAscii c && isAlphaNum c

check :: Bool -> String -> IO ()
check ok = unless ok . fail

nonce :: IO Text
nonce = T.decodeUtf8 . Base64.encode <$> getRandomBytes 32

timed :: Int -> IO a -> IO a
timed seconds job = timeout (seconds * 1000000) job >>= maybe (fail "Drain operation timed out") pure

validName :: Text -> Bool
validName n = T.length n <= 253 && all label (T.splitOn "." n)
  where
    label l = not (T.null l) && T.length l <= 63 && T.head l /= '-' && T.last l /= '-' && T.all (`elem` ("abcdefghijklmnopqrstuvwxyz0123456789-" :: String)) l
