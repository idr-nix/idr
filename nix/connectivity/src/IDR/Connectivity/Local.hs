{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Local
  ( LocalNetwork (..),
    unknownNetwork,
    localNetwork,
    onLink,
    addressOK,
    publicAddress,
    inWorkspace,
    discover,
    Inventory (..),
    inventory,
    emptyInventory,
    watch,
    output,
    objectBytes,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently_)
import Control.Exception (bracket)
import Control.Monad (forM, forever, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.Binary.Get (getWord16host, getWord32host, getWord8, skip)
import Data.Bits ((.&.))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Containers.ListUtils (nubOrd)
import Data.IP
import Data.List (isPrefixOf, isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Time.Clock.POSIX (POSIXTime)
import IDR.Common.File qualified as File
import IDR.Common.Log (logLine, trySync)
import IDR.Common.State (decodeJson)
import IDR.Common.Workspace (Workspace)
import IDR.Common.Workspace qualified as Workspace
import IDR.Connectivity.Types
import IDR.Netlink qualified as NL
import Network.Socket (close)
import Network.Socket.ByteString (recv)
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import System.INotify qualified as N
import System.Posix.Files (fileID, getFileStatus, modificationTimeHiRes)
import System.Posix.Types (FileID)

data LocalNetwork = LocalNetwork
  { assigned :: [(IP, Int)],
    carriers :: Map Int (Maybe Int),
    gateways :: S.Set (Bool, Int, Int, Maybe IP, Maybe IP),
    v4Range :: AddrRange IPv4,
    v6Range :: AddrRange IPv6
  }
  deriving (Eq)

addressOK :: LocalNetwork -> IP -> Bool
addressOK net ip =
  usable ip && case ip of
    IPv4 v -> not (isMatchedTo v net.v4Range)
    IPv6 v -> not (isMatchedTo v net.v6Range)

publicAddress :: LocalNetwork -> IP -> Bool
publicAddress net ip =
  addressOK net ip && case ip of
    IPv4 a -> not (any (isMatchedTo a) ["10.0.0.0/8", "100.64.0.0/10", "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15"])
    IPv6 a -> isMatchedTo a "2000::/3"

onLink :: LocalNetwork -> IP -> Bool
onLink net dest = any same net.assigned
  where
    same (IPv4 a, bits) | IPv4 b <- dest = bits > 0 && isMatchedTo b (makeAddrRange a bits)
    same (IPv6 a, bits) | IPv6 b <- dest = bits > 0 && isMatchedTo b (makeAddrRange a bits)
    same _ = False

unknownNetwork :: Config -> LocalNetwork
unknownNetwork cfg = LocalNetwork [] M.empty S.empty (read (cfg.ipv4Prefix ++ ".0.0/16")) (transport6 cfg)

localNetwork :: Config -> IO LocalNetwork
localNetwork cfg = NL.withRoute $ \sock -> do
  let notInternal name = not (any (`isPrefixOf` name) ["idr-", "idrn", "lo", "veth"])
      net = unknownNetwork cfg
  links <- NL.linkRowsWithFlags sock $ \idx flags attrs -> do
    let name = NL.string 3 attrs
    kind <- maybe "" (NL.string 1) <$> NL.readAttr NL.attributes 18 attrs
    -- IFLA_CARRIER_CHANGES catches a down/up pair coalesced into
    -- one notification, even if the address and gateway are unchanged.
    changes <- NL.number 35 attrs
    pure (idx, flags .&. 0x41 == 0x41 && not (null name) && notInternal name && kind /= "wireguard", changes)
  addrs <- NL.addresses sock
  let up = M.fromList [(idx, changes) | (idx, True, changes) <- links]
      live =
        [ a
        | a <- addrs,
          M.member a.interface up,
          a.global,
          not a.tentative,
          not a.dadFailed,
          not a.deprecated,
          addressOK net a.local
        ]
      here = [(a.local, a.prefixLength) | a <- live]
      carriers = M.restrictKeys up (S.fromList (map (.interface) live))
  -- A router can change without renumbering us. Compare the preferred
  -- default routes, ignoring lifetimes, MTU changes and standby routes.
  gateways <- forM [False, True] $ \v6 ->
    if any ((== v6) . isV6 . fst) here
      then do
        routes <- NL.routeTable sock (if v6 then NL.ipv6 else NL.ipv4) (const True)
        let defaults =
              [ (r.table, fromMaybe 0 r.metric, index, r.gateway, r.preferredSource)
              | r <- routes,
                r.unicast,
                r.prefixLength == 0,
                Just index <- [r.output],
                M.member index up
              ]
            best = M.fromListWith min [(table, metric) | (table, metric, _, _, _) <- defaults]
        pure [(v6, table, index, gw, src) | (table, metric, index, gw, src) <- defaults, M.lookup table best == Just metric]
      else pure []
  pure net {assigned = here, carriers = carriers, gateways = S.fromList (concat gateways)}

discover :: Config -> LocalNetwork -> IO [Candidate]
discover cfg net = do
  explicit <- traverse checkIP cfg.publicAddresses
  let ips = nubOrd (filter (addressOK net) explicit ++ map fst net.assigned)
      both = take 3 (filter isV6 ips) ++ take 3 (filter (not . isV6) ips)
  pure [Candidate Local (Contact ip cfg.listenPort) | ip <- both]

checkIP :: String -> IO IP
checkIP = maybe (fail "Expected an IP address") pure . ipAddress

-- Only a local or lab VM has a workspace. No other machine looks for a peer
-- at a workspace address.
inWorkspace :: Config -> IO Config
inWorkspace cfg = do
  current <- Workspace.current
  peers <- traverse (maybe pure place current) cfg.peers
  pure (cfg :: Config) {peers = peers}
  where
    place :: Workspace -> Request -> IO Request
    place workspace request
      | Just text <- request.workspace =
          checkIP text >>= \case
            IPv6 ip ->
              let address = toIPv6 (Workspace.place workspace (fromIPv6 ip))
               in pure (request :: Request) {addresses = show address : request.addresses}
            IPv4 _ -> fail "Expected an IPv6 workspace address"
      | otherwise = pure request

objectBytes :: (ToJSON a) => a -> B.ByteString
objectBytes a = L.toStrict (encode a) <> "\n"

output :: (ToJSON a) => String -> a -> IO ()
output name value = do
  let file = runtime </> name
      bytes = objectBytes value
  prior <- File.readOptionalFile file
  unless (prior == Just bytes) $ do
    out <- File.privateFile file
    File.write File.Atomic (Just 0o644) out bytes

meshPath, lanPath, mappingPath :: FilePath
meshPath = "/run/idr-mesh-transport"
lanPath = "/run/idr-connectivity-verified"
mappingPath = "/run/idr-connectivity-mapping"

type Cache = Map FilePath ((FileID, POSIXTime), [Service])

data Inventory = Inventory
  { services :: Map Identity [Service],
    hosts :: Map Text [Candidate],
    candidates :: [Candidate],
    cache :: Cache
  }

emptyInventory :: Inventory
emptyInventory = Inventory M.empty M.empty [] M.empty

-- The mesh agent replaces one file per changed declaration. Retain
-- unaffected decoded entries even when another workload is busy.
meshFiles :: Cache -> IO Cache
meshFiles previous = do
  exists <- doesDirectoryExist meshPath
  if not exists
    then pure previous
    else do
      names <- filter (\n -> isSuffixOf ".json" n && not (isPrefixOf "." n)) <$> listDirectory meshPath
      fmap (M.fromList . catMaybes) $ forM names $ \name -> do
        let file = meshPath </> name
        next <- trySync $ do
          info <- getFileStatus file
          let stamp = (fileID info, modificationTimeHiRes info)
          case M.lookup name previous of
            Just old | fst old == stamp -> pure old
            _ -> do
              bytes <- File.readOptionalFile file >>= maybe (fail "Mesh inventory changed while reading") pure
              entries <- versionedFile file bytes "peers"
              pure (stamp, entries)
        case next of
          Right value -> pure (Just (name, value))
          Left _ -> do
            logLine ("Incomplete machine inventory in " ++ file)
            pure ((name,) <$> M.lookup name previous)

versionedFile :: (FromJSON a) => FilePath -> B.ByteString -> Key -> IO a
versionedFile path bytes field = do
  value <- decodeJson path bytes
  either fail pure $ parseEither (\o -> versioned o >> o .: field) value

inventory :: Config -> LocalNetwork -> Inventory -> IO Inventory
inventory cfg net old = do
  files <- if cfg.mesh then meshFiles old.cache else pure M.empty
  let byMachine = M.fromListWith (++) [(s.transport.identity, [s]) | (_, ss) <- M.elems files, s <- ss]
      signed = lanPath </> "peers.json"
  lan <- maybe (pure M.empty) (\b -> versionedFile signed b "peers") =<< File.readOptionalFile signed
  targets <- forM cfg.peers $ \request -> do
    let verified = maybe [] (\k -> M.findWithDefault [] k lan) request.lan
    list <- traverse checkIP (verified ++ request.addresses)
    pure [Candidate Local (Contact ip request.port) | ip <- nubOrd list, addressOK net ip]
  local <- discover cfg net
  let file = mappingPath </> "mapping.json"
  mapped <-
    File.readOptionalFile file >>= \case
      Nothing -> pure []
      Just bytes -> do
        value <- decodeJson file bytes
        c <- either fail pure (parseEither (withObject "port mapping" (\o -> versioned o >> parseJSON value)) value)
        pure [Candidate Mapped c | addressOK net c.address]
  pure (Inventory byMachine targets (local ++ mapped) files)

-- An inotify watch disappears with the directory. Reinstall it on the
-- periodic scan too, as a unit starting after this one can create it.
watch :: (Bool -> IO ()) -> IO ()
watch wake = concurrently_ routes files
  where
    routes = bracket (NL.subscribe 0 2147747281) close $ \sock -> forever $ do
      packet <- recv sock 65536
      when (fromMaybe True (NL.decode (relevant (B.length packet)) packet)) (wake True)
    -- Ignore a single complete RTM_NEWROUTE or RTM_DELROUTE for
    -- a more specific prefix. Rescan on batches or incomplete input.
    relevant size = do
      len <- fromIntegral <$> getWord32host
      kind <- getWord16host
      skip 11
      bits <- getWord8
      pure (size < 28 || size >= 65536 || size /= len || kind `notElem` [24, 25] || bits == 0)
    files = forever $ bracket N.initINotify N.killINotify $ \i -> do
      let install dir = do
            exists <- doesDirectoryExist dir
            if not exists
              then pure False
              else do
                _ <- N.addWatch i [N.MoveIn, N.MoveOut, N.Delete, N.DeleteSelf, N.MoveSelf] (C.pack dir) (const (wake False))
                pure True
      _ <- mapM install [lanPath, meshPath, mappingPath]
      wake False
      threadDelay 30000000
