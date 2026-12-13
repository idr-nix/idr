-- Reconcile endpoint-bound private routes inside one mesh network namespace.
module IDR.IPsec.Routing (run) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (forM_, forever, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.IP (AddrRange, IP (..), IPv6, isMatchedTo)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, listToMaybe)
import Data.Set qualified as S
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, removeIfExists, touch, write)
import IDR.Common.Process (ChildStderr (InheritStderr), readProcessBytes)
import IDR.IPsec.Network
import IDR.IPsec.Policy (LinkAction (..))
import MAlonzo.Code.IDR.IPsec.Foreign (linkAction)
import Network.Socket qualified as Socket
import Network.Socket.ByteString qualified as NSB
import System.Directory (doesDirectoryExist)
import System.Environment (getEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isDoesNotExistError, tryIOError)
import Text.Read (readMaybe)

data Profile = Profile
  { gateway :: Bool,
    peersPath :: FilePath,
    ownRange :: AddrRange IPv6,
    endpoints :: M.Map String Endpoint
  }
  deriving (Eq)

data Endpoint = Endpoint
  { addresses :: [IP],
    remoteCidrs :: [Prefix],
    peerRange :: AddrRange IPv6,
    tunnel :: String
  }
  deriving (Eq)

instance FromJSON Profile where
  parseJSON = withObject "routing profile" $ \o ->
    Profile <$> o .: "gateway" <*> o .: "peersPath" <*> (o .: "ownRange" >>= range) <*> o .: "endpoints"

instance FromJSON Endpoint where
  parseJSON = withObject "routing endpoint" $ \o ->
    Endpoint <$> (o .: "addresses" >>= traverse parseIP) <*> o .: "remoteCidrs" <*> (o .: "peerRange" >>= range) <*> o .: "interface"

range :: (MonadFail m) => String -> m (AddrRange IPv6)
range = maybe (fail "Invalid routing IPv6 range") pure . readMaybe

localDevice, groupId, protocol :: String
localDevice = "idr-ipsec-local"
-- Set the ownership group atomically with RTM_NEWLINK.
groupId = "1229214257"
protocol = "228"

tunnelMetric, fallbackMetric :: Int
tunnelMetric = 128
fallbackMetric = 32000

ownedLinks :: IO (M.Map String Link)
ownedLinks =
  M.fromList
    . map (\link -> (interfaceName link, link))
    . filter (\link -> group link `elem` [Just (Number 1229214257), Just (String "1229214257")])
    <$> links []

newLink :: String -> String -> [String] -> IO ()
newLink name kind' args =
  ip (["link", "add", "name", name, "group", groupId, "type", kind'] ++ args)

data Address = Address IP Int Bool

instance FromJSON Address where
  parseJSON = withObject "ip address" $ \o ->
    Address <$> (o .: "local" >>= parseIP) <*> o .: "prefixlen" <*> ((||) <$> (o .:? "tentative" .!= False) <*> (o .:? "dadfailed" .!= False))

newtype InterfaceAddresses = InterfaceAddresses {addressesOnInterface :: [Address]}

instance FromJSON InterfaceAddresses where
  parseJSON = withObject "interface addresses" $ \o ->
    InterfaceAddresses <$> o .: "addr_info"

interfaceAddresses :: [String] -> String -> IO [Address]
interfaceAddresses args name =
  concatMap addressesOnInterface <$> ipJSON @[InterfaceAddresses] (args ++ ["address", "show", "dev", name])

ownAddress :: AddrRange IPv6 -> IO (Maybe IPv6)
ownAddress expected = do
  found <- interfaceAddresses ["-6"] "idr-mesh"
  case [value | Address (IPv6 value) 128 False <- found, value `isMatchedTo` expected] of
    [value] -> pure (Just value)
    _ -> pure Nothing

peerAddress :: FilePath -> String -> AddrRange IPv6 -> IO (Maybe IPv6)
peerAddress directory peer expected = do
  bytes <- tryIOError (readOptionalFile (directory </> (peer ++ ".json")))
  pure $ do
    file <- either (const Nothing) id bytes
    value <- decodeStrict' file
    remote <- parseMaybe parsePeer value
    if remote `isMatchedTo` expected then Just remote else Nothing
  where
    parsePeer = withObject "mesh peer file" $ \o -> do
      version <- o .: "version"
      unless (version == (1 :: Int)) (fail "Unknown mesh peer file version")
      -- The tunnel belongs to the peer's address. Removing it while a
      -- replacement starts would send unreachable errors to live sessions.
      -- Choosing one of two members could hand it the other's private routes.
      o .: "members" >>= \case
        [entry] -> withObject "mesh instance" (\instance' -> instance' .: "address" >>= maybe (fail "Invalid IPv6 peer address") pure . readMaybe) entry
        _ -> fail "Expected exactly one peer instance"

localAddresses :: [IP] -> IO ()
localAddresses wanted = do
  currentLink <- M.lookup localDevice <$> ownedLinks
  case currentLink of
    Nothing -> newLink localDevice "dummy" []
    Just link -> unless (kind link == Just "dummy") (fail "Unexpected private address interface type")
  ip ["link", "set", localDevice, "addrgenmode", "none", "up"]
  current <- interfaceAddresses [] localDevice
  let desired = S.fromList (map hostPrefix wanted)
      present = S.fromList [hostPrefix value | Address value length' _ <- current, length' == hostLength value]
      hostLength (IPv4 _) = 32
      hostLength (IPv6 _) = 128
  forM_ (desired S.\\ present) $ \prefix ->
    ip (["addr", "add", show prefix, "dev", localDevice] ++ ["nodad" | family prefix == "-6"])
  forM_ current $ \(Address value length' _) ->
    when (hostPrefix value `S.notMember` desired || length' /= hostLength value) $
      ip ["addr", "del", show value ++ "/" ++ show length', "dev", localDevice]

protected :: Bool -> Endpoint -> S.Set Prefix
protected router spec =
  S.fromList (if router then map hostPrefix (addresses spec) else remoteCidrs spec)

fallbacks :: Profile -> Bool -> IO ()
fallbacks profile remove = do
  current <- S.fromList . map fst <$> routes [] "unreachable" protocol fallbackMetric
  let desired
        | remove = S.empty
        | otherwise = S.unions (map (protected (gateway profile)) (M.elems (endpoints profile)))
  forM_ [("add", desired S.\\ current), ("del", current S.\\ desired)] $ \(op, networks) ->
    forM_ networks $ \prefix ->
      ip [family prefix, "route", op, "unreachable", show prefix, "metric", show fallbackMetric, "proto", protocol]

pathMatches :: Link -> (IPv6, IPv6) -> IO Bool
pathMatches link (local, remote) = do
  unless (kind link == Just "ip6tnl") (fail ("Unexpected tunnel type on " ++ interfaceName link))
  let endpoints' = parseMaybe (\o -> (,) <$> (o .: "local" >>= parseIP) <*> (o .: "remote" >>= parseIP)) (info link)
  pure (endpoints' == Just (IPv6 local, IPv6 remote))

connect :: Bool -> Endpoint -> Maybe (IPv6, IPv6) -> Maybe Link -> M.Map Prefix (Maybe IP) -> IO ()
connect router spec endpoints' current installed = do
  matches <- case (current, endpoints') of
    (Just link, Just pair) -> pathMatches link pair
    _ -> pure False
  let dev = tunnel spec
      action = linkAction (isJust current) (isJust endpoints') matches
      withdraw = ip ["link", "del", "dev", dev]
      create = forM_ endpoints' $ \(local, remote) ->
        newLink dev "ip6tnl" ["mode", "any", "local", show local, "remote", show remote, "dev", "idr-mesh", "encaplimit", "none"]
  rebuilt <- case action of
    Withdraw -> withdraw >> pure False
    Create -> create >> pure True
    Replace -> withdraw >> create >> pure True
    Keep -> pure False
  forM_ endpoints' $ \_ -> do
    when (rebuilt || maybe True (notElem "UP" . flags) current) $ do
      -- The firewall checks quoted ICMP packets before admitting them.
      unless router $
        writeFile ("/proc/sys/net/ipv4/conf" </> dev </> "rp_filter") "0\n"
      ip ["link", "set", dev, "addrgenmode", "none", "up"]
    let old = if rebuilt then M.empty else installed
        desired = protected router spec
        source prefix
          | router = Nothing
          | otherwise = listToMaybe (filter ((== family prefix) . ipFamily) (addresses spec))
        routeArgs prefix = [show prefix, "dev", dev, "metric", show tunnelMetric, "proto", protocol]
    forM_ desired $ \prefix -> do
      let wanted = source prefix
      unless (M.lookup prefix old == Just wanted) $
        ip ([family prefix, "route", if M.member prefix old then "replace" else "add"] ++ routeArgs prefix ++ maybe [] (\src -> ["src", show src]) wanted)
    forM_ (M.keysSet old S.\\ desired) $ \prefix ->
      ip ([family prefix, "route", "del"] ++ routeArgs prefix)

forwarding :: String -> Bool -> IO ()
forwarding name enabled =
  forM_ [("ipv4", "forwarding"), ("ipv6", "force_forwarding")] $ \(family', field) -> do
    let path = "/proc/sys/net" </> family' </> "conf" </> name </> field
        value = if enabled then "1\n" else "0\n"
    changed <- tryIOError $ do
      old <- BS.readFile path
      unless (old == value) (BS.writeFile path value)
    case changed of
      Right () -> pure ()
      Left err -> do
        exists <- doesDirectoryExist (takeDirectory path)
        when (exists || not (isDoesNotExistError err)) (ioError err)

reconcile :: Profile -> IO ()
reconcile profile = do
  local <- ownAddress (ownRange profile)
  devices <- ownedLinks
  rows <- routes [] "unicast" protocol tunnelMetric
  let installed = M.fromListWith M.union [(dev, M.singleton prefix (preferredSource route)) | (prefix, route) <- rows, Just dev <- [device route]]
      router = gateway profile
  when router (forwarding "ipsec0" True)
  forM_ (M.toList (endpoints profile)) $ \(peer, spec) -> do
    remote <- peerAddress (peersPath profile) peer (peerRange spec)
    let dev = tunnel spec
        pair = (,) <$> local <*> remote
    connect router spec pair (M.lookup dev devices) (M.findWithDefault M.empty dev installed)
    when router (forM_ pair (const (forwarding dev True)))

clean :: Profile -> IO ()
clean profile = do
  devices <- ownedLinks
  let tunnels = S.fromList (map tunnel (M.elems (endpoints profile)))
      names = if gateway profile then tunnels else S.insert localDevice tunnels
  when (gateway profile) (forwarding "ipsec0" False)
  forM_ (M.keysSet devices `S.intersection` names) $ \name -> ip ["link", "del", "dev", name]
  fallbacks profile True

notifyReady :: IO ()
notifyReady = do
  path <- getEnv "NOTIFY_SOCKET"
  let destination = case path of
        '@' : rest -> '\NUL' : rest
        _ -> path
  bracket (Socket.socket Socket.AF_UNIX Socket.Datagram Socket.defaultProtocol) Socket.close $ \socket ->
    NSB.sendAllTo socket "READY=1" (Socket.SockAddrUnix destination)

run :: String -> FilePath -> IO ()
run action config = do
  profile <- readProfile config
  runtime <- getEnv "RUNTIME_DIRECTORY"
  let marker = runtime </> "ready"
      state = runtime </> "installed.json"
  removeIfExists marker
  previous <- traverse (either fail pure . eitherDecodeStrict') =<< readOptionalFile state
  case action of
    "clean" -> do
      mapM_ clean previous
      removeIfExists state
    "run" -> do
      forM_ previous $ \old -> when (old /= profile) (clean old)
      -- Save the applied profile so ExecStopPost can clean it across a switch.
      file <- privateFile state
      write Atomic Nothing file =<< BS.readFile config
      (status, _) <- readProcessBytes InheritStderr "nft" ["list", "table", "inet", "idr_ipsec_routing"]
      unless (status == ExitSuccess) (fail "The IPsec routing firewall is unavailable")
      fallbacks profile False
      unless (gateway profile) $ localAddresses (concatMap addresses (M.elems (endpoints profile)))
      reconcile profile
      touch marker
      notifyReady
      forever (threadDelay 2000000 >> reconcile profile)
    _ -> fail ("Unknown IPsec routing action " ++ action)
