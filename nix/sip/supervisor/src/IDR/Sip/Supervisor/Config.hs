-- The files that a Kamailio generation starts with.
module IDR.Sip.Supervisor.Config
  ( Context (..),
    replicaNetwork,
    remoteInstances,
    certificatesHash,
    certificatesValid,
    fingerprint,
    kamailioConfig,
    prepareSlot,
    launch,
    freeSlots,
    dialogTables,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Data.Aeson (FromJSON (..), withObject, (.!=), (.:?))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isPrefixOf, nub, sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import IDR.Common.File (Durability (Atomic), listIfPresent, privateFile, readOptionalFile, readRegularFile, removeIfExists, write)
import IDR.Common.Log (logLine, trySync)
import IDR.Common.MeshValue (thisVersion)
import IDR.Sip.Network
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Gateway
import IDR.Sip.Supervisor.Render (stagedFile)
import IDR.Sip.Supervisor.Rpc
import IDR.Sip.Valkey
import Numeric (readHex)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesPathExist, removePathForcibly)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Signals (sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Process (CreateProcess (env), callProcess, proc, readCreateProcessWithExitCode, readProcessWithExitCode)

-- What a supervisor works with from its start to its end.
data Context = Context
  { at :: Paths,
    directory :: FilePath,
    network :: Network,
    privateBinds :: [Text],
    recovering :: Bool,
    -- The first port of the gateway's kamailioPorts: generations run on these
    -- ports from start to end.
    first :: Int
  }

port' :: Context -> Slot -> Int
port' context = slotPort (first context)

shown :: (Show a) => a -> Text
shown = T.pack . show

-- The addresses of the gateway's instances on the mesh.
replicaNetwork :: Gateway -> Text
replicaNetwork gateway = meshPrefix gateway <> ":" <> T.intercalate ":" (T.chunksOf 4 (T.take 12 (gatewayId gateway))) <> "::/96"

-- Other machines' instances of the gateway, by their addresses, if the gateway has
-- replicas.
remoteInstances :: Context -> Gateway -> IO [Text]
remoteInstances context gateway
  | not (replicas gateway) = pure []
  | otherwise = do
      listed <- decoded (peersDirectory </> (T.unpack (gatewayId gateway) ++ ".json"))
      pure [found | found <- maybe [] addressesOf listed, canonical found /= canonical (mesh (network context))]

newtype Peers = Peers {addressesOf :: [Text]}

instance FromJSON Peers where
  parseJSON = withObject "peer" $ \o -> do
    thisVersion o
    listed <- o .:? "instances" .!= []
    Peers . catMaybes <$> mapM (withObject "instance" (.:? "address")) listed

-- What the Kamailio of a slot knows that only appears at run time: its
-- sockets, on its slot's ports, which the switch helper sends the gateway's
-- ports to, and the addresses and keys of the gateway. `remote` is another
-- machine's instance of the gateway that it learns of the others from, if any.
-- `previous` is the port of the generation that it takes over from, if any;
-- until then, it does not register at providers. `writer` names its CDR
-- files and SIP captures apart from those of another start of the slot.
instanceConfig :: Context -> Gateway -> Slot -> Maybe Text -> Maybe Int -> Text -> IO Text
instanceConfig context gateway slot remote previous writer = do
  topology <- key (at context) (recovery gateway) "topology"
  nonces <- key (at context) (recovery gateway) "nonces"
  let net = network context
      own = mesh net
      to = port' context slot
      config = slotDirectory (at context) slot
      mask = fromMaybe "" (case (public4 (public net), public6 (public net)) of (Just found, _) -> Just found; (_, found) -> found)
      define name value = "#!define " <> name <> " \"" <> value <> "\""
      number name value = "#!define " <> name <> " " <> value
      serverId = case readHex ('1' : T.unpack (T.take 6 (sha256 (TE.encodeUtf8 own)))) :: [(Integer, String)] of
        [(value, "")] -> value
        _ -> 1
      families = [(link, shownPublic) | (Just link, Just shownPublic) <- [(link4 net, public4 (public net)), (link6 net, public6 (public net))]]
      -- topoh looks up the mask for each socket by its name when the gateway
      -- advertises both address families to private carriers.
      maskPerSocket = length (privateAddresses gateway) > 1
      socketName name = if maskPerSocket then " name \"" <> name <> "\"" else ""
      -- The offset of each transport's socket from the slot's port.
      publicLines =
        [ "listen=" <> (if over == "wss" then "tls" else over) <> ":" <> bracket' link <> ":" <> shown (to + offset) <> " advertise " <> bracket' shownPublic <> ":" <> shown advertised <> socketName (over <> if T.any (== ':') link then "6" else "4")
        | (link, shownPublic) <- families,
          (over, offset) <- [("udp", 0), ("tcp", 0), ("tls", 1), ("wss", 2)],
          Just advertised <- [listener (listeners gateway) over]
        ]
      -- Kamailio selects outgoing sockets by protocol and address family.
      -- These slot sockets have no DNAT, advertised service port or ingress rule.
      outgoingTls = not (Map.null (tlsClients (tls gateway))) && not (isJust (tls' (listeners gateway)))
      outgoingLines = ["listen=tls:" <> bracket' link <> ":" <> shown (to + 1) <> socketName (if T.any (== ':') link then "tls6" else "tls4") | outgoingTls, (link, _) <- families]
      listens =
        [ define "MESH6" own,
          define "MESH_NETWORK" (meshPrefix gateway <> "::/48"),
          define "MESH_PORT" (shown to),
          -- Every generation's mesh port, from the first.
          number "KAMAILIO_PORTS_FROM" (shown (first context)),
          number "SLOTS" (shown (length slots)),
          -- The IDs of its dialogs, in the gateway's Valkey, which other
          -- generations load: those of each slot, from its own.
          number "DIALOG_ID_START" (shown slot),
          define "DIALOG_DB_URL" ("redis://127.0.0.1:6379/" <> shown dialogDatabase),
          define "MESH_ENTRY" ("sip:[" <> own <> "]:5060"),
          define "PUBLIC4" (fromMaybe "" (public4 (public net))),
          define "PUBLIC6" (fromMaybe "" (public6 (public net))),
          define "LINK_NETWORKS" (T.intercalate "," (catMaybes [(<> "/32") <$> link4 net, (<> "/128") <$> link6 net])),
          -- An empty topoh mask uses the socket's advertised address, so a
          -- dual-stack private gateway stays reachable in the carrier's family.
          define "MASK_IP" (if maskPerSocket then "" else bracket' mask),
          define "MASK_KEY" topology,
          define "AUTH_SECRET" nonces,
          define "RPC_SOCKET" ("unix:" <> T.pack (config </> "kamailio.ctl")),
          define "REGISTRATIONS_DB_URL" ("text://" <> T.pack (slotRegistrations (at context) slot)),
          define "REG_DB_URL" ("text://" <> T.pack (config </> "reg")),
          define "REG_CONTACT" (bracket' mask <> ":" <> maybe "" shown (case udp (listeners gateway) of Just found -> Just found; Nothing -> tcp (listeners gateway))),
          define "PUBLIC6_TCP" (case (link6 net, tcp (listeners gateway)) of (Just link, Just _) -> "tcp:[" <> link <> "]:" <> shown to; _ -> ""),
          define "PUBLIC6_TLS" (case link6 net of Just link | outgoingTls || isJust (tls' (listeners gateway)) -> "tls:[" <> link <> "]:" <> shown (to + 1); _ -> ""),
          define "TLS_CONFIG" (T.pack (config </> "tls.cfg")),
          number "WSS_PORT" (if isJust (wss (listeners gateway)) then shown (to + 2) else "0"),
          define "WSS_ORIGINS" (T.unwords (origins gateway)),
          define "MESH_SOCKET_UDP" ("udp:[" <> own <> "]:" <> shown to),
          define "MESH_SOCKET_TCP" ("tcp:[" <> own <> "]:" <> shown to),
          -- Kamailio instances of the gateway, here and on other machines,
          -- which share registrations: their network, where this one takes
          -- their messages, and where it finds them. Each has its own
          -- server_id.
          define "REPLICA_NETWORK" (replicaNetwork gateway),
          define "DMQ_SERVER" ("sip:[" <> own <> "]:" <> shown to),
          -- Where it learns registrations: this machine's current
          -- generation, which may be itself, and another machine's
          -- instance, which tells it of the others.
          define "DMQ_LOCAL" ("sip:[" <> own <> "]:5060")
        ]
          -- A newly elected gateway restores its dialogs while starting. A
          -- replacement on the same machine loads the draining ones later.
          ++ ["#!define RESTORE_DIALOGS" | recovery gateway && previous == Nothing]
          ++ maybe [] (\found -> ["#!define REMOTE", define "DMQ_REMOTE" ("sip:[" <> found <> "]:5060")]) remote
          -- The generation that it takes over from, which keeps the
          -- connections that it has: the same address, which DMQ takes for
          -- the same node unless named.
          ++ maybe [] (\found -> ["#!define PREVIOUS", define "DMQ_PREVIOUS" ("sip:[" <> own <> "]:" <> shown found)]) previous
          ++ [number "REG_ACTIVE" (if isJust previous then "0" else "1")]
          -- Its own CDR files and SIP captures, beside those of other
          -- generations.
          ++ maybe [] (\found -> [define "CDRS_NAME" ("cdrs-" <> shown slot <> "-" <> writer), define "CDRS_FILE" ("name=cdrs-" <> shown slot <> "-" <> writer <> ";extension=.jsonl;interval=" <> shown (rotation found))]) (cdrs gateway)
          ++ [define "CAPTURES_PREFIX" ("sip-" <> shown slot <> "-" <> writer <> "-") | isJust (captures gateway)]
          -- The same for every generation here, which pings the machine's
          -- phones.
          ++ ["server_id=" <> shown serverId, "listen=tcp:[" <> own <> "]:" <> shown to <> socketName "mesh-tcp"]
          ++ ["listen=tls:[" <> own <> "]:" <> shown (to + 1) <> socketName "mesh-tls" | meshTls (tls gateway)]
          -- Every generation's mesh ports, and the gateway's, are this one's
          -- too: it takes over the calls of those that are gone.
          ++ ["alias=[" <> own <> "]:5060", "alias=[" <> own <> "]:5061"]
          ++ concat [["alias=[" <> own <> "]:" <> shown (port' context other), "alias=[" <> own <> "]:" <> shown (port' context other + 1)] | other <- slots]
      -- A public UDP socket first: Kamailio names Call-IDs of its own
      -- requests, such as registrations at providers, after the first
      -- socket's address, which is not the mesh's then. The mesh's TCP and
      -- TLS sockets stay the defaults of their family.
      isUdp = ("listen=udp:" `T.isPrefixOf`)
  pure (T.unlines (filter isUdp publicLines ++ ["listen=udp:[" <> own <> "]:" <> shown to <> socketName "mesh-udp"] ++ listens ++ filter (not . isUdp) publicLines ++ outgoingLines))

-- The certificate that the gateway presents where it has none of its names, as
-- on the mesh: made once for the gateway on this machine.
ownCertificate :: Paths -> IO FilePath
ownCertificate paths' = do
  let file = state paths' </> "certificate.pem"
  present <- doesPathExist file
  unless present $ do
    let secret' = file ++ ".key"
        certificate = file ++ ".crt"
    void (readProcessWithExitCode "openssl" ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "36500", "-subj", "/CN=idr-sip-gateway", "-keyout", secret', "-out", certificate] "")
    both <- (<>) <$> BS.readFile certificate <*> BS.readFile secret'
    target <- privateFile file
    write Atomic (Just 0o600) target both
    mapM_ removeIfExists [secret', certificate]
  pure file

-- The files of the certificates that Kamailio serves.
served :: Paths -> Gateway -> IO [(Certificate, FilePath)]
served paths' gateway = catMaybes <$> forM (certificates (tls gateway)) (\certificate -> fmap ((,) certificate) <$> stagedFile paths' (path certificate))

-- Each SNI name chooses a server profile. Client profiles are selected by the
-- trunk's server_id, with the host and system trust bundle as defaults.
tlsProfiles :: Paths -> Gateway -> IO [(Text, Map.Map Text Text)]
tlsProfiles paths' gateway = do
  found <- served paths' gateway
  let tls' = tls gateway
      identity file = Map.fromList [("certificate", T.pack file), ("private_key", T.pack file)]
      identityOf = Map.filterWithKey (\parameter _ -> parameter `elem` ["certificate", "private_key"])
      servedNames = Map.fromList [(T.toLower name, identity file) | (certificate, file) <- found, name <- domains certificate]
      configured = tlsServers tls'
      names = Map.delete "default" (Map.unionWith Map.union configured servedNames)
      hasIdentity profile = Map.member "certificate" profile && Map.member "private_key" profile
      firstNative = listToMaybe (filter hasIdentity (Map.elems configured))
  fallback <- case found of
    (_, file) : _ -> pure (identity file)
    []
      | Just profile <- firstNative -> pure (identityOf profile)
      | meshTls tls' -> identity <$> ownCertificate paths'
      | otherwise -> pure (identity "")
  let base = Map.fromList [("method", "TLSv1.2+"), ("verify_certificate", "no"), ("require_certificate", "no")]
      outbound = Map.fromList [("verify_certificate", "yes"), ("require_certificate", "yes"), ("ca_list", "/etc/ssl/certs/ca-certificates.crt")] <> base
      defaultServer = Map.findWithDefault Map.empty "default" configured <> fallback <> base
      -- Last matching domain wins. Exact names take precedence over wildcards.
      ordered = sortOn (\(name, _) -> (not ("*." `T.isPrefixOf` name), T.length name)) (Map.toList names)
      server (name, profile) =
        let match = case T.stripPrefix "*." name of
              Just domain' -> Map.fromList [("server_name", domain'), ("server_name_mode", "2")]
              Nothing -> Map.singleton "server_name" name
         in ("server:any", profile <> match <> identityOf defaultServer <> base)
      client (name, profile) = ("client:any", Map.singleton "server_id" name <> profile <> outbound)
  pure ([("server:default", defaultServer), ("client:default", base)] ++ map server ordered ++ map client (Map.toList (tlsClients tls')))

tlsConfig :: Paths -> Gateway -> IO Text
tlsConfig paths' gateway = do
  profiles <- tlsProfiles paths' gateway
  let quoted value = "\"" <> T.replace "\"" "\\\"" (T.replace "\\" "\\\\" value) <> "\""
      section (header, profile) = ("[" <> header <> "]") : [parameter <> " = " <> quoted value | (parameter, value) <- Map.toList profile]
  pure (T.unlines (concatMap section profiles))

-- What the certificates that Kamailio serves consist of.
certificatesHash :: Paths -> Gateway -> IO Text
certificatesHash paths' gateway = do
  found <- served paths' gateway
  let profiles = Map.elems (tlsClients (tls gateway)) ++ Map.elems (tlsServers (tls gateway))
      files = nub (map snd found ++ [T.unpack file | profile <- profiles, parameter <- ["certificate", "private_key", "ca_list", "crl"], Just file <- [Map.lookup parameter profile]])
  hashes <- mapM (fmap (either (const "unreadable") sha256) . trySync . readRegularFile) files
  pure (sha256 (TE.encodeUtf8 (T.concat hashes)))

-- Whether the files of the TLS profiles hold what Kamailio loads, before a new
-- generation takes a slot for them: each certificate and its key, which a
-- profile may take from the default or a served name, the CA lists and CRLs.
certificatesValid :: Paths -> Gateway -> IO Bool
certificatesValid paths' gateway = do
  profiles <- map snd <$> tlsProfiles paths' gateway
  let readPem args input = readProcessWithExitCode "openssl" args (T.unpack input)
      pathsFor parameter = nub [T.unpack file | profile <- profiles, Just file <- [Map.lookup parameter profile], not (T.null file)]
      identities = nub [(cert, keyFile) | profile <- profiles, let cert = Map.findWithDefault "" "certificate" profile, let keyFile = Map.findWithDefault "" "private_key" profile, not (T.null cert && T.null keyFile)]
  pairs <- forM identities $ \(cert, keyFile) -> do
    (certStatus, pub, _) <- readPem ["x509", "-in", T.unpack cert, "-noout", "-pubkey"] ""
    (keyStatus, pub', _) <- readPem ["pkey", "-in", T.unpack keyFile, "-pubout"] ""
    pure (certStatus == ExitSuccess && keyStatus == ExitSuccess && pub == pub')
  cas <- forM (pathsFor "ca_list") $ \file -> do
    (firstCert, _, _) <- readPem ["x509", "-in", file, "-noout"] ""
    (bundle, _, _) <- readPem ["crl2pkcs7", "-nocrl", "-certfile", file, "-out", "/dev/null"] ""
    pure (firstCert == ExitSuccess && bundle == ExitSuccess)
  crls <- forM (pathsFor "crl") $ \file -> do
    (status, _, _) <- readPem ["crl", "-in", file, "-noout"] ""
    pure (status == ExitSuccess)
  directories <- mapM doesDirectoryExist (pathsFor "ca_path")
  pure (and (pairs ++ cas ++ crls ++ directories))

-- What a reload applies: the configuration and the secrets.
fingerprint :: Paths -> FilePath -> IO Text
fingerprint paths' from = do
  secrets <- map ((runtime paths' </> "secrets") </>) . sort . filter (not . isPrefixOf ".") <$> listIfPresent (runtime paths' </> "secrets")
  hashes <- mapM (fmap sha256 . BS.readFile) ([from </> "gateway.json", from </> "kamailio.cfg", from </> "gateway.cfg"] ++ secrets)
  pure (sha256 (TE.encodeUtf8 (T.concat hashes)))

-- What Kamailio starts with, the same for every slot: a change starts a new
-- generation.
kamailioConfig :: Context -> IO Text
kamailioConfig context = do
  gateway <- settings (directory context)
  script <- BS.readFile (directory context </> "kamailio.cfg")
  own <- BS.readFile (directory context </> "gateway.cfg")
  instance' <- instanceConfig context gateway (Slot 0) (if replicas gateway then Just "::" else Nothing) Nothing ""
  profiles <- tlsConfig (at context) gateway
  pure (sha256 (script <> own <> TE.encodeUtf8 instance' <> TE.encodeUtf8 profiles))

-- The versions of the dialogs' tables in the gateway's Valkey, which Kamailio
-- checks when it starts.
dialogTables :: IO ()
dialogTables = forM_ [("dialog", "7"), ("dialog_vars", "1")] $ \(name, version) -> do
  set <- valkey dialogDatabase ["HSET", "version:entry::" <> name, "table_name", name, "table_version", version]
  case set of
    Just (Number _) -> pure ()
    _ -> logLine ("Valkey did not take the version of the table " ++ BC.unpack name)

-- The files that the Kamailio of a slot starts with: the configuration, the
-- table of the provider registrations that it makes, and a copy of the
-- client registrations that the current one knows.
prepareSlot :: Context -> Slot -> Maybe Slot -> IO ()
prepareSlot context slot previous = do
  gateway <- settings (directory context)
  let paths' = at context
      config = slotDirectory paths' slot
      copy name = BS.readFile (directory context </> name) >>= BS.writeFile (config </> name)
  dialogTables
  removePathForcibly config
  createDirectoryIfMissing True (config </> "reg")
  mapM_ copy ["kamailio.cfg", "gateway.cfg"]
  remote <- take 1 <$> remoteInstances context gateway
  writer <- (floor :: Double -> Integer) . (* 1000) . realToFrac <$> getPOSIXTime
  instanceConfig context gateway slot (case remote of found : _ -> Just found; [] -> Nothing) (port' context <$> previous) (shown writer) >>= BS.writeFile (config </> "instance.cfg") . TE.encodeUtf8
  tlsConfig paths' gateway >>= BS.writeFile (config </> "tls.cfg") . TE.encodeUtf8
  BS.writeFile (config </> "reg" </> "version") "id(int,auto) table_name(str) table_version(int)\n1:uacreg:5\n"
  -- Its registrations at providers begin once it is the current generation.
  -- It holds their passwords: for Kamailio's user alone.
  do
    table <- BS.readFile (runtime paths' </> "db" </> "uacreg")
    target <- privateFile (config </> "reg" </> "uacreg")
    write Atomic (Just 0o600) target table
  let registrations' = slotRegistrations paths' slot
      current = state paths' </> "registrations"
  present <- doesPathExist current
  own <- if present then (==) <$> canonicalizePath current <*> canonicalizePath registrations' else pure False
  -- The current registrations: those that the slot itself left, a copy, or
  -- none, also when the copy fails.
  copied <-
    if own
      then pure True
      else
        if present
          then do
            removePathForcibly registrations'
            (status, _, _) <- readProcessWithExitCode "cp" ["--recursive", "--dereference", current, registrations'] ""
            pure (status == ExitSuccess)
          else pure False
  -- Kamailio does not start with a table that it cannot read, as one that
  -- it wrote on a full disk or while it was killed: the slot starts without
  -- registrations then, and phones register again.
  let location = registrations' </> "location"
  table <- if copied then either (const Nothing) id <$> trySync (readOptionalFile location) else pure Nothing
  let readable = maybe False (\found -> "id(int,auto) ruid(str) " `BS.isPrefixOf` found && "\n" `BS.isSuffixOf` found) table
  when (copied && not readable) $ logLine ("Kamailio could not read the registrations in " ++ location ++ "; slot " ++ show slot ++ " starts without them")
  unless readable $ do
    removePathForcibly registrations'
    createDirectoryIfMissing True registrations'
    BS.writeFile location "id(int,auto) ruid(str) username(str) domain(str,null) contact(str) received(str,null) path(str,null) expires(int) q(double) callid(str) cseq(int) last_modified(int) flags(int) cflags(int) user_agent(str) socket(str,null) methods(int,null) instance(str,null) reg_id(int) server_id(int) connection_id(int) keepalive(int) partition(int)\n"
  -- The table of the tables' versions, which never changes.
  BS.writeFile (registrations' </> "version") "id(int,auto) table_name(str) table_version(int)\n1:location:9\n"
  callProcess "chmod" ["--recursive", "go-rwx", registrations']
  -- Where it writes CDRs and captures, in the gateway's state directory.
  mapM_ (createDirectoryIfMissing True) (catMaybes [cdrsDirectory <$> cdrs gateway, captures gateway])

-- Whether a process listens on a port of a slot's ten, over UDP or TCP.
portHeld :: Int -> IO Bool
portHeld from = do
  (_, listed, _) <- readProcessWithExitCode "ss" ["-Hlnut", "sport >= :" ++ show from ++ " and sport <= :" ++ show (from + 9)] ""
  pure (trim listed /= "")

-- The slots that a new generation can take: no generation has them, and no
-- process listens on their ports, as workers of a Kamailio whose main
-- process was killed.
freeSlots :: Context -> [Slot] -> IO [Slot]
freeSlots context used = filterM (fmap not . portHeld . port' context) (filter (`notElem` used) slots)

-- Starts the Kamailio of a slot, which goes into the background and logs to
-- the journal. Returns its process ID once it answers RPC, or nothing.
launch :: Context -> Slot -> IO (Maybe ProcessID)
launch context slot = do
  gateway <- settings (directory context)
  inherited <- getEnvironment
  let config = slotDirectory (at context) slot
      -- Shared memory for TLS too: each process loads the CAs once for
      -- every client profile, one for each host of a TLS trunk, and every
      -- configured server profile.
      memory = 256 + 96 * (Map.size (tlsClients (tls gateway)) + Map.size (tlsServers (tls gateway)))
      -- Private memory of each process, in which Kamailio parses its
      -- configuration and db_text reads the gateway's tables, with rows for
      -- 100000 entries at once: Kamailio's 8 MB leave too little room for
      -- them. In UTC, as the names of its captures are.
      kamailio = (proc "kamailio" ["-m", show memory, "-M", "32", "-Y", config </> "run", "-P", config </> "kamailio.pid", "-f", config </> "kamailio.cfg"]) {env = Just (("TZ", "UTC") : filter ((/= "TZ") . fst) inherited)}
  createDirectoryIfMissing True (config </> "run")
  (status, _, errors') <- readCreateProcessWithExitCode kamailio ""
  if status /= ExitSuccess
    then logLine ("Kamailio in slot " ++ show slot ++ " did not start: " ++ trim errors') >> pure Nothing
    else do
      written <- readOptionalFile (config </> "kamailio.pid")
      let process = written >>= fmap (fromInteger . fst) . BC.readInteger . BC.dropWhile (== ' ')
          wait :: Int -> IO (Maybe ProcessID)
          wait left = do
            answers <- succeeded <$> rpcAt (at context) slot ["core.version"]
            running <- maybe (pure False) alive process
            if answers
              then pure process
              else
                if left <= 1 || not running
                  then do
                    logLine ("Kamailio in slot " ++ show slot ++ " does not answer")
                    when running $ mapM_ (void . trySync . signalProcess sigTERM) process
                    pure Nothing
                  else threadDelay 500000 >> wait (left - 1)
      wait 60
