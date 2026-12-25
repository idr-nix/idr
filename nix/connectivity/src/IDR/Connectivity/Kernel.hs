{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NoFieldSelectors #-}

module IDR.Connectivity.Kernel
  ( prepare,
    retire,
    retiring,
    install,
    release,
    Damage (..),
    audit,
    unanswered,
    generation,
    advertise,
    acknowledged,
    translations,
  )
where

import Control.Exception (bracket, throwIO)
import Control.Monad (forM_, guard, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.Bits ((.|.))
import Data.ByteArray (convert)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Builder.Extra qualified as BB
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Containers.ListUtils (nubOrd)
import Data.IP
import Data.List (intercalate, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Word (Word16)
import IDR.Common.File qualified as File
import IDR.Common.Log (trySync)
import IDR.Common.Process
import IDR.Connectivity.Local (LocalNetwork, objectBytes, onLink, output)
import IDR.Connectivity.Telemetry qualified as T
import IDR.Connectivity.Types
import IDR.Netlink qualified as NL
import IDR.Netlink.Nft qualified as Nft
import IDR.Underlay.Transport qualified as Transport
import Network.Socket (Socket, close)
import Network.Socket.ByteString (recv, sendAll)
import System.Exit (ExitCode (..))
import System.Timeout (timeout)
import Text.Read (readMaybe)

run :: String -> [String] -> String -> IO ()
run command args input = do
  (rc, _, err) <- filterBytes command args (C.pack input)
  unless (rc == ExitSuccess) (fail (command ++ ": " ++ C.unpack (B.take 512 err)))

prepare :: Config -> Pair -> IO ()
prepare cfg local = do
  (code, _) <- readProcessBytes CloseStderr "ip" ["link", "show", "dev", device]
  when (code /= ExitSuccess) $
    callChild "ip" ["tuntap", "add", "dev", device, "mode", "tun"]
  -- The device survives the process so existing kernel translations need
  -- no controller to forward traffic during a restart.
  run "ip" ["-batch", "-"] $
    unlines
      [ "link set dev " ++ device ++ " up mtu 65535",
        "addr replace " ++ show local.ipv4 ++ "/16 dev " ++ device,
        "addr replace " ++ show local.ipv6 ++ "/" ++ show (mlen (transport6 cfg)) ++ " dev " ++ device ++ " nodad"
      ]

retire :: IO ()
retire = do
  run "nft" ["-f", "-"] "destroy table inet idr_connectivity\n"
  (rc, _) <- readProcessBytes CloseStderr "ip" ["link", "show", "dev", device]
  when (rc == ExitSuccess) $ callChild "ip" ["tuntap", "del", "dev", device, "mode", "tun"]

generation :: (ToJSON a) => a -> String
generation value = show (hash (objectBytes value) :: Digest SHA256)

advertise :: Config -> Map IP Identity -> [AddrRange IPv6] -> [Route] -> IO String
advertise cfg previous prefixes routes = do
  let renumber = [(show old, show (alias6 cfg owner)) | (old, owner) <- M.toList previous] ++ [(show old, show (transport6 cfg)) | old <- prefixes]
      stamp = generation (renumber, routes)
  output "paths.json" (object ["version" .= (1 :: Int), "generation" .= stamp, "paths" .= routes, "renumber" .= renumber])
  pure stamp

acknowledged :: String -> IO Bool
acknowledged stamp = do
  bytes <- File.readOptionalFile "/run/idr-network/connectivity.json"
  let get = withObject "route acknowledgement" $ \o -> versioned o >> o .: "generation"
  pure ((bytes >>= decodeStrict' >>= parseMaybe get) == Just stamp)

data Translation = Translation
  { wire :: IP,
    localSource :: Maybe IP,
    incoming :: Set IP,
    targets :: [Ports],
    listeners :: [Ports],
    lan :: Bool
  }
  deriving (Eq)

type Translations = Map IP Translation

translations :: LocalNetwork -> [Route] -> Translations
translations net routes =
  M.fromList
    [(selected r, Translation c.address r.source (admit r c) (merge r.ports) (merge r.listeners) (onLink net c.address)) | r <- routes, Direct c <- [r.path]]
  where
    -- Retain a last known path through a missed observation, unless
    -- another machine has since proved possession of that address.
    proven = S.unions (map (.verified) routes)
    admit r c
      | S.null r.verified && S.notMember c.address proven = S.singleton c.address
      | otherwise = r.verified

merge :: [Ports] -> [Ports]
merge = foldr insert [] . sort
  where
    insert x (y : ys)
      | fromIntegral x.to + 1 >= (fromIntegral y.from :: Int) = insert (Ports x.from (max x.to y.to)) ys
    insert x xs = x : xs

range :: Ports -> String
range r = show r.from ++ if r.from == r.to then "" else "-" ++ show r.to

protocols :: [(String, String, Bool)]
protocols = [("ip", "4", False), ("ip6", "6", True)]

-- The addresses under which this machine knows its peers.
stable :: Config -> Bool -> String
stable cfg v6 = if v6 then show (transport6 cfg) else cfg.ipv4Prefix ++ ".0.0/16"

-- The elements of the sets and maps by name. Those of a map have a value.
type Elements = Map (IP, Maybe Ports) (Maybe IP)

contents :: T.Telemetry -> Translations -> Map String Elements
contents metrics rules = M.fromList (concatMap family protocols)
  where
    family (_, index, v6) =
      let matches = [(target, rule) | (target, rule) <- M.toList rules, isV6 rule.wire == v6]
          -- A NAT can give several machines the same address. Never guess
          -- which stable address belongs to an unsolicited packet.
          inbound =
            M.mapMaybe
              id
              ( M.fromListWith
                  (\_ _ -> Nothing)
                  [(wire, Just (target, r.listeners)) | (target, r) <- matches, wire <- S.toList r.incoming]
              )
          set name entries = (name ++ index, M.fromList entries)
       in [ set "out" [((target, Just p), Just r.wire) | (target, r) <- matches, p <- r.targets],
            set "back" [((target, Just p), Just r.wire) | (target, r) <- matches, p <- r.listeners],
            set "src" [((target, Nothing), Just address) | (target, r) <- matches, Just address <- [r.localSource]],
            set "in" [((wire, Nothing), Just target) | (wire, (target, _)) <- M.toList inbound],
            set "peers" [((wire, Just p), Nothing) | (wire, (_, listeners)) <- M.toList inbound, p <- listeners],
            set "targets" [((target, Just p), Nothing) | (target, r) <- matches, p <- r.targets],
            set "listeners" [((target, Just p), Nothing) | (target, r) <- matches, p <- r.listeners]
          ]
            ++ [ set name [((target, Nothing), Nothing) | (target, r) <- matches, r.lan == direct]
               | T.enabled metrics,
                 (name, direct) <- [("lan", True), ("public", False)]
               ]

data Chain = Chain {name :: String, hook :: Maybe String, body :: [String]}

-- Match only local UDP listener ports in the incoming direction. An
-- address can also be a gateway for unrelated traffic and services.
chains :: T.Telemetry -> Config -> Pair -> [Chain]
chains metrics cfg local =
  [ nat "outgoing" "output priority dstnat" $
      concat
        [ [ "dnat " ++ ip ++ " to " ++ ip ++ " daddr . udp dport map @out" ++ index,
            -- A listener also sends first to a port that the peer chose, as
            -- after a path change that ended the flow the peer had started.
            "dnat " ++ ip ++ " to " ++ ip ++ " daddr . udp sport map @back" ++ index
          ]
        | (ip, index, _) <- protocols
        ],
    -- A new flow in the other direction must leave from the address
    -- the peer verified. Only the original destination is still an alias.
    nat "source" "postrouting priority srcnat" $
      concat
        [ [ match ++ "snat " ++ ip ++ " to ct original " ++ ip ++ " daddr map @src" ++ index,
            match ++ "masquerade"
          ]
        | (ip, index, v6) <- protocols,
          let match = "ct status dnat " ++ ip ++ " saddr " ++ self v6 ++ " "
        ],
    nat
      "incoming"
      "prerouting priority dstnat"
      [onPort ip index ++ "fib daddr type local dnat " ++ ip ++ " to " ++ self v6 | (ip, index, v6) <- protocols],
    nat
      "peer"
      "input priority srcnat"
      [onPort ip index ++ ip ++ " daddr " ++ self v6 ++ " snat " ++ ip ++ " to " ++ ip ++ " saddr map @in" ++ index | (ip, index, v6) <- protocols],
    Chain
      "sending"
      (Just "type filter hook output priority mangle")
      ["meta l4proto udp " ++ ip ++ " daddr " ++ stable cfg v6 ++ " goto sent" ++ index | (ip, index, v6) <- protocols],
    Chain
      "receiving"
      (Just "type filter hook input priority srcnat + 5")
      ["ct status dnat meta l4proto udp " ++ ip ++ " saddr " ++ stable cfg v6 ++ " goto received" ++ index | (ip, index, v6) <- protocols]
  ]
    ++ concat [[sent f, received f] | f <- protocols]
  where
    self v6 = show (if v6 then local.ipv6 else local.ipv4)
    nat name at = Chain name (Just ("type nat hook " ++ at))
    onPort ip index = "iifname != \"" ++ device ++ "\" " ++ ip ++ " saddr . udp dport @peers" ++ index ++ " "
    measure field direction (ip, index, _) =
      [ ip ++ " " ++ field ++ " @" ++ name ++ index ++ " counter name " ++ direction ++ name ++ index
      | T.enabled metrics,
        name <- ["lan", "public"]
      ]
    -- Evidence that a path which answered before stopped doing so. A healthy
    -- flow stays in "answered", so that its packets cost one hash lookup to
    -- send and two to receive, and never add or remove an element. WireGuard
    -- answers one-way data only every ten seconds. A flow that starts gets
    -- two seconds for its first answer, and only a later packet makes it
    -- pending: a lone keepalive that expects no answer never does.
    -- A listener also sends to an ephemeral client port. If traffic to
    -- the listener alone is blocked, its outgoing handshakes can look like
    -- replies on the client. The listener must detect the loss as well.
    sent f@(ip, index, _) =
      Chain ("sent" ++ index) Nothing $
        ["ct state established ct status ! dnat accept"]
          ++ measure "daddr" "tx" f
          ++ track "dport" "targets"
          ++ track "sport" "listeners"
      where
        at name = "@" ++ name ++ index
        track field set =
          let key = ip ++ " daddr . udp " ++ field
           in [ key ++ " " ++ at "answered" ++ " accept",
                key ++ " " ++ at "unproven" ++ " update " ++ at "unproven" ++ " { " ++ key ++ " } update " ++ at "pending" ++ " { " ++ key ++ " } accept",
                key ++ " " ++ at set ++ " add " ++ at "unproven" ++ " { " ++ key ++ " } update " ++ at "answered" ++ " { " ++ key ++ " timeout 2s } accept"
              ]
    received f@(ip, index, _) =
      Chain ("received" ++ index) Nothing $
        measure "saddr" "rx" f ++ track "sport" "targets" ++ track "dport" "listeners"
      where
        at name = "@" ++ name ++ index
        track field set =
          let key = ip ++ " saddr . udp " ++ field
           in [ key ++ " " ++ at "answered" ++ " update " ++ at "answered" ++ " { " ++ key ++ " } accept",
                key ++ " " ++ at set ++ " delete " ++ at "unproven" ++ " { " ++ key ++ " } delete " ++ at "pending" ++ " { " ++ key ++ " } update " ++ at "answered" ++ " { " ++ key ++ " } accept"
              ]

-- Filled by the rules. An element has to outlive one interval between the
-- packets that refresh it, and one in "unproven" must expire before the
-- flow's one in "answered".
observations :: [(String, Int)]
observations = [("answered", 12), ("unproven", 10), ("pending", 9)]

-- An audit recognizes a rule by its comment.
mark :: String -> String
mark = take 16 . digest . C.pack

digest :: B.ByteString -> String
digest bytes = show (hash bytes :: Digest SHA256)

-- The table without any element.
skeleton :: T.Telemetry -> Config -> Pair -> String
skeleton metrics cfg local =
  unlines $
    ["table inet idr_connectivity {", "set revision { type ipv6_addr; }"]
      ++ concatMap sets protocols
      ++ concatMap chain (chains metrics cfg local)
      ++ ["}"]
  where
    sets (_, index, _) =
      let host = "ipv" ++ index ++ "_addr"
          ports = host ++ " . inet_service"
          size = max 16384 (4 * cfg.maxPeers)
       in [ kind ++ " " ++ name ++ index ++ " { type " ++ body ++ "; }"
          | (kind, name, body) <-
              [ ("map", "out", ports ++ " : " ++ host ++ "; flags interval"),
                ("map", "back", ports ++ " : " ++ host ++ "; flags interval"),
                ("map", "src", host ++ " : " ++ host),
                ("map", "in", host ++ " : " ++ host),
                ("set", "peers", ports ++ "; flags interval"),
                ("set", "targets", ports ++ "; flags interval"),
                ("set", "listeners", ports ++ "; flags interval")
              ]
                ++ [("set", name, ports ++ "; flags dynamic,timeout; timeout " ++ show seconds ++ "s; size " ++ show size) | (name, seconds) <- observations]
                ++ [("set", name, host) | T.enabled metrics, name <- ["lan", "public"]]
          ]
            ++ ["counter " ++ direction ++ name ++ index ++ " {}" | T.enabled metrics, name <- ["lan", "public"], direction <- ["tx", "rx"]]
    chain c =
      ["chain " ++ c.name ++ " {"]
        ++ [h ++ "; policy accept;" | Just h <- [c.hook]]
        ++ [rule ++ " comment \"" ++ mark rule ++ "\"" | rule <- c.body]
        ++ ["}"]

elements :: String -> String -> Elements -> [String]
elements verb set entries =
  [ verb ++ " element inet idr_connectivity " ++ set ++ " { " ++ intercalate ", " (map render (M.toList entries)) ++ " }"
  | not (M.null entries)
  ]
  where
    render ((ip, ports), value) = show ip ++ maybe "" ((" . " ++) . range) ports ++ maybe "" ((" : " ++) . show) value

-- Identifies the table's rules and elements within the table itself. An
-- update removes the revision that it starts from, so that the kernel
-- refuses it as a whole on any other state.
revision :: T.Telemetry -> Config -> Pair -> Translations -> Elements
revision metrics cfg local rules = M.singleton (IPv6 (toIPv6b (map fromIntegral (B.unpack bytes))), Nothing) Nothing
  where
    bytes = B.take 16 (convert (hash (built (BB.string7 (skeleton metrics cfg local) <> M.foldMapWithKey entry rules)) :: Digest SHA256))
    entry target r =
      addressBytes target
        <> addressBytes r.wire
        <> maybe (BB.word8 0) (\ip -> BB.word8 1 <> addressBytes ip) r.localSource
        <> BB.word32BE (fromIntegral (S.size r.incoming))
        <> foldMap addressBytes r.incoming
        <> ranges r.targets
        <> ranges r.listeners
        <> BB.word8 (fromIntegral (fromEnum r.lan))
    ranges rs = BB.word32BE (fromIntegral (length rs)) <> foldMap (\r -> BB.word16BE r.from <> BB.word16BE r.to) rs

replaceTable :: T.Telemetry -> Config -> Pair -> Translations -> IO ()
replaceTable metrics cfg local rules =
  run "nft" ["-f", "-"] $
    unlines $
      ["destroy table inet idr_connectivity", skeleton metrics cfg local]
        ++ concatMap (uncurry (elements "add")) (M.toList (contents metrics rules))
        ++ elements "add" "revision" (revision metrics cfg local rules)

-- False when the table is not in the old state.
updateTable :: T.Telemetry -> Config -> Pair -> Translations -> Translations -> IO Bool
updateTable metrics cfg local old new = do
  (rc, _, _) <- filterBytes "nft" ["-f", "-"] (C.pack (unlines script))
  pure (rc == ExitSuccess)
  where
    changed = changes old new
    -- Peers with the same address determine each other's elements.
    wires = S.unions [r.incoming | rules <- [old, new], r <- M.elems (M.restrictKeys rules changed)]
    related = contents metrics . M.filterWithKey (\k r -> S.member k changed || not (S.disjoint wires r.incoming))
    (before, after) = (related old, related new)
    difference = M.intersectionWith differing
    ends rule = (rule.wire, rule.localSource)
    moved = M.filterWithKey (\k rule -> fmap ends (M.lookup k new) /= Just (ends rule)) old
    script =
      elements "delete" "revision" (revision metrics cfg local old)
        ++ concatMap (uncurry (elements "delete")) (M.toList (difference before after))
        ++ concatMap (uncurry (elements "add")) (M.toList (difference after before))
        -- What the previous address answered says nothing about the next.
        ++ [ command
           | (_, index, v6) <- protocols,
             (name, _) <- observations,
             command <-
               elements "destroy" (name ++ index) $
                 M.fromList
                   [((target, Just (Ports p p)), Nothing) | (target, rule) <- M.toList moved, isV6 rule.wire == v6, r <- rule.targets ++ rule.listeners, p <- [r.from .. r.to]]
           ]
        ++ elements "add" "revision" (revision metrics cfg local new)

-- The entries of the first map that the second does not have.
differing :: (Ord k, Eq v) => Map k v -> Map k v -> Map k v
differing = M.differenceWith (\a b -> if a == b then Nothing else Just a)

-- A forgotten peer can still have a WireGuard endpoint. Its IPv6 alias
-- carries enough key bytes to move the entire prefix without a peer list.
retiring :: Config -> Pair -> Identity -> IO ([NL.AddressInfo], [AddrRange IPv6])
retiring cfg local (Identity self) = do
  assigned <- NL.addressesOn device
  let previous a = case a.local of
        IPv4 ip -> a.prefixLength == 16 && a.local /= local.ipv4 && drop 2 (fromIPv4 ip) == [0, 1]
        IPv6 ip ->
          a.local /= local.ipv6
            && a.prefixLength >= 8
            && a.prefixLength <= mlen (transport6 cfg)
            && a.prefixLength `mod` 8 == 0
            && ip `isMatchedTo` "fd00::/8"
            && not (addr (transport6 cfg) `isMatchedTo` makeAddrRange ip a.prefixLength)
            && Transport.aliasIn (makeAddrRange ip a.prefixLength) self == ip
      obsolete = filter previous assigned
      prefixes = [makeAddrRange ip a.prefixLength | a <- obsolete, IPv6 ip <- [a.local]]
  pure (obsolete, prefixes)

install :: T.Telemetry -> Config -> Pair -> Maybe Translations -> Translations -> Set IP -> [NL.AddressInfo] -> IO ()
install metrics cfg local previous new retired obsolete = do
  let old = fromMaybe M.empty previous
  updated <- if previous == Just new then pure True else updateTable metrics cfg local old new
  unless updated (replaceTable metrics cfg local new)
  -- A masqueraded socket can keep using a deprecated address even
  -- when the selected remote address and the rules haven't changed.
  let affected = if updated then (\prior -> changes prior new <> retired) <$> previous else Nothing
  settle cfg local affected retired new obsolete

release :: [NL.AddressInfo] -> IO ()
release obsolete =
  unless (null obsolete) $
    run "ip" ["-batch", "-"] (unlines ["addr del " ++ show a.local ++ "/" ++ show a.prefixLength ++ " dev " ++ device | a <- obsolete])

-- The peers whose rules differ.
changes :: Translations -> Translations -> Set IP
changes old new = M.keysSet (differing old new) <> M.keysSet (differing new old)

data Damage = Interface | Firewall deriving (Eq, Show)

-- Compare the kernel's state with what the translations call for. Repair
-- and report what differs, and write nothing otherwise.
audit :: T.Telemetry -> Config -> Pair -> Translations -> IO [Damage]
audit metrics cfg local rules = do
  attached <- interfaceIntact cfg local
  unless attached (prepare cfg local)
  listed <- trySync (Nft.query "list table inet idr_connectivity" >>= events)
  intact <- case listed of
    Right table -> pure (tableIntact metrics cfg local rules table)
    Left err -> do
      -- A failed dump need not mean the table was removed. Do not
      -- overwrite the live mappings on an incomplete observation.
      catalog <- Nft.query "list tables inet" >>= events
      names <- either fail pure $ parseEither (traverse tableName) catalog
      if Just "idr_connectivity" `elem` names then throwIO err else pure False
  unless intact $ replaceTable metrics cfg local rules >> settle cfg local Nothing S.empty rules []
  pure ([Interface | not attached] ++ [Firewall | not intact])
  where
    tableName :: Object -> Parser (Maybe String)
    tableName row = row .:? "table" >>= traverse (.: "name")

interfaceIntact :: Config -> Pair -> IO Bool
interfaceIntact cfg local = do
  links <- NL.withRoute $ \s -> NL.linkRows s $ \_ up attrs -> do
    mtu <- NL.number 4 attrs
    pure (NL.string 3 attrs == device && up && mtu == Just 65535)
  addresses <- NL.addressesOn device
  let assigned = [(a.local, a.prefixLength) | a <- addresses]
  pure (or links && all (`elem` assigned) [(local.ipv4, 16), (local.ipv6, mlen (transport6 cfg))])

tableIntact :: T.Telemetry -> Config -> Pair -> Translations -> [Object] -> Bool
tableIntact metrics cfg local rules found = parseMaybe observed found == Just expected
  where
    layout = chains metrics cfg local
    expected =
      ( [Nothing],
        M.fromList [(c.name, "accept" <$ c.hook) | c <- layout],
        M.fromList [(c.name, map (Just . mark) c.body) | c <- layout],
        M.insert "revision" (revision metrics cfg local rules) (contents metrics rules)
      )
    observed :: [Object] -> Parser ([Maybe Value], Map String (Maybe String), Map String [Maybe String], Map String Elements)
    observed objects = do
      let each :: Key -> (Object -> Parser a) -> Parser [a]
          each kind parse = catMaybes <$> mapM (\o -> o .:? kind >>= traverse parse) objects
          dynamic = [name ++ index | (name, _) <- observations, (_, index, _) <- protocols]
          collection o = do
            name <- o .: "name"
            if name `elem` dynamic
              then pure Nothing
              else do
                entries <- o .:? "elem" .!= []
                Just . (name,) . M.fromList <$> mapM element entries
      -- A table can be disabled by a flag.
      tables <- each "table" (.:? "flags")
      hooks <- each "chain" (\o -> (,) <$> o .: "name" <*> o .:? "policy")
      bodies <- each "rule" (\o -> (,) <$> o .: "chain" <*> ((: []) <$> o .:? "comment"))
      sets <- (++) <$> each "set" collection <*> each "map" collection
      pure (tables, M.fromList hooks, M.fromListWith (flip (++)) bodies, M.fromList (catMaybes sets))
    element :: Value -> Parser ((IP, Maybe Ports), Maybe IP)
    element value@(Array _) = parseJSON value >>= \(key, target) -> (,) <$> transport key <*> (Just <$> literal target)
    element value = (,Nothing) <$> transport value
    transport (Object o) = o .: "concat" >>= \(ip, ports) -> (,) <$> literal ip <*> (Just <$> portRange ports)
    transport value = (,Nothing) <$> literal value
    portRange (Object o) = uncurry Ports <$> o .: "range"
    portRange value = (\p -> Ports p p) <$> parseJSON value

literal :: Value -> Parser IP
literal value = parseJSON value >>= maybe (fail "Invalid address") pure . readMaybe

-- The objects in nft's JSON output.
events :: B.ByteString -> IO [Object]
events bytes = either fail pure (eitherDecodeStrict' bytes >>= parseEither (.: "nftables"))

data Tuple = Tuple {source :: IP, destination :: IP, sourcePort :: Word16, destinationPort :: Word16}

-- A connection keeps the translation of its first packet. Delete those of
-- the given peers, or of all, that the rules translate differently now,
-- in either direction, and leave every other one alone. This talks to the
-- kernel itself: conntrack(8) reads the whole table for each deletion.
settle :: Config -> Pair -> Maybe (Set IP) -> Set IP -> Translations -> [NL.AddressInfo] -> IO ()
settle cfg local peers retired rules obsolete = do
  let previous t a =
        t.source == a.local && case (t.source, t.destination) of
          (IPv4 src, IPv4 dst) -> dst `isMatchedTo` makeAddrRange src a.prefixLength
          (IPv6 src, IPv6 dst) -> dst `isMatchedTo` makeAddrRange src a.prefixLength
          _ -> False
      remove o r = not (consistent o r) || any (previous o) obsolete || any (previous r) obsolete
  bracket (NL.subscribe 12 0) close $ \s -> forM_ [NL.ipv4, NL.ipv6] $ \af -> do
    let header = B.pack [af, 0, 0, 0]
        -- The kernel filters by protocol, and by address for a few peers.
        filters = case peers of
          Just some | S.size some <= 16 -> [select key [ip] | ip <- S.toList some, isV6 ip == (af == NL.ipv6), key <- [1, 2]]
          _ -> [select 1 []]
    stale <- concat <$> mapM (\selection -> catMaybes <$> NL.exchange s 0x101 0x100 True (header <> selection) (connection remove af)) filters
    forM_ (batches (nubOrd stale)) (forget s . map (header <>))
  where
    -- A tuple with the number of its direction and the fields that count.
    select key ips =
      nested 25 [attribute key (built (BB.word32Host (if null ips then 8 else 10)))]
        <> nested key ([nested 1 [attribute (if isV6 ip then 4 else 2) (built (addressBytes ip))] | ip <- ips] <> [nested 2 [attribute 1 (B.singleton 17)]])
    connection remove af = do
      _ <- NL.address NL.ipv4 -- As long as the header.
      attrs <- NL.attributes
      original <- tuple af 1 attrs
      reply <- tuple af 2 attrs
      pure $! case (original, reply) of
        (Just o, Just r) | remove o r -> Just (identify attrs)
        _ -> Nothing
    tuple af key attrs =
      NL.readAttr NL.attributes key attrs >>= \case
        Nothing -> pure Nothing
        Just parts -> do
          host <- fromMaybe M.empty <$> NL.readAttr NL.attributes 1 parts
          protocol <- fromMaybe M.empty <$> NL.readAttr NL.attributes 2 parts
          let base = if af == NL.ipv6 then 2 else 0
              port k = M.findWithDefault B.empty k protocol
          from <- NL.readAttr (NL.address af) (base + 1) host
          to <- NL.readAttr (NL.address af) (base + 2) host
          pure $ do
            guard (M.lookup 1 protocol == Just (B.singleton 17))
            (sport, dport) <- portsOf (port 2 <> port 3)
            Tuple <$> from <*> to <*> pure sport <*> pure dport
    -- The original tuple, its zone and the connection's ID.
    identify attrs = B.concat [attribute (if key == 1 then 0x8001 else key) value | (key, value) <- M.toList (M.restrictKeys attrs (S.fromList [1, 12, 18]))]
    consistent o r =
      (not (peer o.destination) || (sent o r && S.notMember r.destination retired))
        && (not (peer r.destination) || (received o r.destination && S.notMember o.destination retired))
    sent o r = case M.lookup o.destination rules of
      Just rule
        | allows rule.targets o.destinationPort || allows rule.listeners o.sourcePort ->
            rule.wire == r.source && all (== r.destination) rule.localSource
      _ -> o.destination == r.source
    received o target = case M.lookup target rules of
      Just rule -> S.member o.source rule.incoming && allows rule.listeners o.destinationPort
      Nothing -> o.source == target
    peer ip =
      ip /= alias local ip && case ip of
        IPv4 v4 -> v4 `isMatchedTo` range4
        IPv6 v6 -> v6 `isMatchedTo` transport6 cfg
    range4 = read (stable cfg False)
    batches [] = []
    batches xs = let (now, later) = splitAt 128 xs in now : batches later

-- Only the last deletion of a batch is acknowledged when it succeeds. A
-- connection can expire before its deletion.
forget :: Socket -> [B.ByteString] -> IO ()
forget s payloads = do
  let count = length payloads
      message i payload =
        built
          ( BB.word32Host (fromIntegral (16 + B.length payload))
              <> BB.word16Host 0x102
              <> BB.word16Host (if i == count then 5 else 1)
              <> BB.word32Host (if i == count then 1 else 0)
              <> BB.word32Host 0
          )
          <> payload
      acknowledge = do
        answer <- recv s 65536
        let field at = B.take 4 (B.drop at answer)
        unless (field 16 `elem` map (built . BB.int32Host) [0, -2]) (fail "Cannot delete UDP connection")
        unless (field 8 == built (BB.word32Host 1)) acknowledge
  sendAll s (B.concat (zipWith message [1 ..] payloads))
  timeout 5000000 acknowledge >>= maybe (fail "Timed out deleting UDP connections") pure

addressBytes :: IP -> BB.Builder
addressBytes (IPv4 ip) = BB.word32BE (fromIPv4w ip)
addressBytes (IPv6 ip) = let (a, b, c, d) = fromIPv6w ip in foldMap BB.word32BE [a, b, c, d]

built :: BB.Builder -> B.ByteString
built = L.toStrict . BB.toLazyByteString

attribute :: Word16 -> B.ByteString -> B.ByteString
attribute key value = built (BB.word16Host (fromIntegral size) <> BB.word16Host key) <> value <> B.replicate (mod (-size) 4) 0
  where
    size = 4 + B.length value

nested :: Word16 -> [B.ByteString] -> B.ByteString
nested key = attribute (0x8000 .|. key) . B.concat

-- Probe the service path only when it has a recently transmitted packet
-- that the peer has not answered. The ordinary scan reads just these
-- bounded sets, independent of the host's other tracked connections.
unanswered :: T.Telemetry -> Map IP Route -> IO (Map Identity Activity)
unanswered metrics direct = do
  -- nft filters the netlink dump by a single set name. Combining two
  -- list-set commands in a batch can silently lose one of the sets.
  let families = S.map isV6 (M.keysSet direct)
      queries =
        ["list set inet idr_connectivity " ++ (if v6 then "pending6" else "pending4") | v6 <- S.toList families]
          ++ ["reset counters table inet idr_connectivity" | T.enabled metrics]
  found <- concat <$> mapM (\command -> Nft.query command >>= events) queries
  sets <- mapM (either fail pure . parseEither extract) found
  unless (length (mapMaybe fst sets) == S.size families) (fail "Missing connectivity set")
  forM_ (mapMaybe snd sets) $ \(name, packets, size) ->
    forM_ (M.lookup name counters) $ \(direction, path) -> T.traffic metrics direction path packets size
  let waiting = S.fromList (concat (mapMaybe fst sets))
      pending = M.fromListWith S.union [(ip, S.singleton port) | (ip, port) <- S.toList waiting]
      -- A setup reply, such as an admission challenge, is not proof
      -- that the data port is reachable.
      otherService (ip, port) = case M.lookup ip direct of
        Just r -> any (\p -> p.from /= port && S.notMember p.from r.setupPorts) (r.ports ++ r.listeners)
        Nothing -> False
      checkFamilies = S.toList (S.map (isV6 . fst) (S.filter otherService waiting))
      answers v6 = do
        raw <- Nft.query ("list set inet idr_connectivity " ++ if v6 then "answered6" else "answered4")
        rows <- events raw >>= mapM (either fail pure . parseEither extract)
        case mapMaybe fst rows of
          [seen] ->
            pure
              ( M.fromListWith
                  S.union
                  [ (ip, S.singleton port)
                  | pair@(ip, port) <- seen,
                    M.member ip pending,
                    S.notMember pair waiting,
                    Just r <- [M.lookup ip direct],
                    S.notMember port r.setupPorts,
                    allows r.ports port || allows r.listeners port
                  ]
              )
          _ -> fail "Missing reply observations"
  responding <- M.unions <$> mapM answers checkFamilies
  pure
    ( M.fromList
        [ (r.identity, Activity unansweredPorts (M.findWithDefault S.empty ip responding))
        | (ip, unansweredPorts) <- M.toList pending,
          Just r <- [M.lookup ip direct]
        ]
    )
  where
    extract :: Object -> Parser (Maybe [(IP, Word16)], Maybe (String, Int, Int))
    extract obj = do
      addresses <- obj .:? "set" >>= traverse (\o -> (o .:? "elem" .!= []) >>= traverse host)
      counter <- obj .:? "counter" >>= traverse (\o -> (,,) <$> o .: "name" <*> o .: "packets" <*> o .: "bytes")
      pure (addresses, counter)
    host item = do
      value <- item .: "elem"
      tuple <- value .: "val"
      (ip, port) <- tuple .: "concat" :: Parser (Value, Word16)
      (,port) <$> literal ip
    counters :: Map String (T.Direction, T.Path)
    counters =
      M.fromList
        [ (dir ++ kind ++ suffix, (action, T.Path tier family))
        | (dir, action) <- [("tx", T.Transmit), ("rx", T.Receive)],
          (kind, tier) <- [("lan", T.Lan), ("public", T.Public)],
          (suffix, family) <- [("4", T.IPv4), ("6", T.IPv6)]
        ]
