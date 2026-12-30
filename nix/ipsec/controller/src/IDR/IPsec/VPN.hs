-- Manage an IPsec gateway's XFRM interface and its connection in the host IKE daemon.
module IDR.IPsec.VPN (run) where

import Control.Concurrent (threadDelay)
import Control.Exception (catch, displayException, finally, throwIO)
import Control.Monad (filterM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (find)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe)
import Data.PEM (PEM (..), pemParseBS, pemWriteBS)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.X509 (decodeSignedCertificate)
import IDR.Common.File (Durability (Atomic), listIfPresent, optionalFile, privateFile, readOptionalFile, readRegularFile, removeIfExists, touch, write)
import IDR.Common.Process (callChild, filterBytes)
import IDR.IPsec.Identity qualified as Identity
import IDR.IPsec.Metrics qualified as Metrics
import IDR.IPsec.Network
import IDR.IPsec.Vici qualified as Vici
import System.Directory (doesDirectoryExist, doesPathExist, getSymbolicLinkTarget)
import System.Exit (ExitCode (ExitSuccess))
import System.FileLock (SharedExclusive (Exclusive), withFileLock)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Posix.Files (getSymbolicLinkStatus, isSymbolicLink)
import Text.Read (readMaybe)

data Credentials = PSK FilePath | Certificate FilePath FilePath FilePath

instance FromJSON Credentials where
  parseJSON = withObject "IKE credentials" $ \o ->
    o .:? "psk" >>= \case
      Just path -> pure (PSK path)
      Nothing -> Certificate <$> o .: "certificate" <*> o .: "privateKey" <*> o .: "ca"

-- A further strongSwan setting of the connection or child, as VICI takes it.
newtype Setting = Setting Vici.Field

instance FromJSON Setting where
  parseJSON (String value) = pure (Setting (Vici.Atom (encodeUtf8 value)))
  parseJSON value = Setting . Vici.Items . map encodeUtf8 <$> parseJSON value

data Site = Site
  { siteName :: String,
    metrics :: Maybe FilePath,
    interfaceId :: String,
    localAddress :: Maybe Text,
    remoteAddresses :: [Text],
    localId :: Text,
    remoteId :: Text,
    localSubnets :: [Text],
    remoteSubnets :: [Text],
    credentials :: Credentials,
    ikeProposals :: [Text],
    espProposals :: [Text],
    ikeRekeyTime :: Text,
    childRekeyTime :: Text,
    dpdDelay :: Text,
    initiate :: Bool,
    forceEncapsulation :: Bool,
    connectionSettings :: M.Map Text Setting,
    childSettings :: M.Map Text Setting
  }

instance FromJSON Site where
  parseJSON = withObject "IPsec site" $ \o ->
    Site
      <$> o .: "name"
      <*> o .: "metrics"
      <*> o .: "ifId"
      <*> o .: "localAddress"
      <*> o .: "remoteAddresses"
      <*> o .: "localId"
      <*> o .: "remoteId"
      <*> o .: "localSubnets"
      <*> o .: "remoteSubnets"
      <*> o .: "credentials"
      <*> o .: "ikeProposals"
      <*> o .: "espProposals"
      <*> o .: "ikeRekeyTime"
      <*> o .: "childRekeyTime"
      <*> o .: "dpdDelay"
      <*> o .: "initiate"
      <*> o .: "forceEncapsulation"
      <*> o .: "connectionSettings"
      <*> o .: "childSettings"

runtime, xfrm, protocol :: String
runtime = "/run/idr-ipsec"
xfrm = "ipsec0"
protocol = "242"

guardMetric :: Int
guardMetric = 42760

connectionName :: Site -> ByteString
connectionName site = BC.pack ("idr-site-" ++ siteName site)

siteFile :: Site -> FilePath -> FilePath
siteFile site file = runtime </> siteName site </> file

withCredentialLock :: IO a -> IO a
withCredentialLock action = withFileLock (runtime </> ".credentials.lock") Exclusive (const action)

field :: ByteString -> ByteString -> (ByteString, Vici.Field)
field name value = (name, Vici.Atom value)

textList :: ByteString -> [Text] -> (ByteString, Vici.Field)
textList key values = (key, Vici.Items (map encodeUtf8 values))

optionalList :: ByteString -> [Text] -> Vici.Message
optionalList key values = [textList key values | not (null values)]

command :: Vici.Connection -> ByteString -> Vici.Message -> IO ()
command ike op args = Vici.request ike op args >> pure ()

discardUnusedKeys :: Vici.Connection -> IO ()
discardUnusedKeys ike = do
  -- VICI keys are global. Retain keys until their last active site is gone.
  directories <- filterM doesDirectoryExist . map (runtime </>) =<< listIfPresent runtime
  used <- S.fromList . catMaybes <$> traverse (readOptionalFile . (</> "key-id")) directories
  keys <- Vici.values "keys" <$> Vici.request ike "get-keys" []
  forM_ keys $ \key ->
    unless (key `S.member` used) $ command ike "unload-key" [field "id" key]

revokeShared :: Vici.Connection -> ByteString -> IO ()
revokeShared ike name = do
  shared <- Vici.values "keys" <$> Vici.request ike "get-shared" []
  when (name `elem` shared) $ command ike "unload-shared" [field "id" name]

readCertificates :: FilePath -> IO [PEM]
readCertificates path = do
  certificates <- either fail pure . pemParseBS =<< readRegularFile path
  let chain = filter ((== "CERTIFICATE") . pemName) certificates
  forM_ chain $ \pem -> either fail (const (pure ())) (decodeSignedCertificate (pemContent pem))
  pure chain

publicKey :: [String] -> ByteString -> IO ByteString
publicKey args input = do
  (status, output, _) <- filterBytes "openssl" args input
  unless (status == ExitSuccess) $ fail "Could not extract IKE public key"
  pure output

loadCredentials :: Site -> Vici.Connection -> IO (Vici.Message, Vici.Message, Maybe ByteString)
loadCredentials site ike = case credentials site of
  PSK path -> do
    secret <- stripSuffix "\r" . stripSuffix "\n" <$> readRegularFile path
    when (BS.null secret) $ fail "The site PSK is empty"
    command
      ike
      "load-shared"
      [field "id" (connectionName site), field "type" "IKE", field "data" secret, textList "owners" [remoteId site]]
    pure ([field "auth" "psk"], [field "auth" "psk"], Nothing)
  Certificate certPath keyPath caPath -> do
    chain <- readCertificates certPath
    cas <- readCertificates caPath
    case (chain, cas) of
      (leaf : intermediates, _ : _) -> do
        key <- readRegularFile keyPath
        certified <- publicKey ["x509", "-pubkey", "-noout"] (pemWriteBS leaf)
        actual <- publicKey ["pkey", "-pubout", "-passin", "pass:"] key
        unless (certified == actual) $ fail "The local IKE certificate and private key do not match"
        forM_ (intermediates ++ cas) $ \ca ->
          command ike "load-cert" [field "type" "X509", field "flag" "CA", field "data" (pemContent ca)]
        response <- Vici.request ike "load-key" [field "type" "any", field "data" key]
        keyId <- maybe (fail "VICI did not return an ID for the loaded key") pure (Vici.atom "id" response)
        -- Per-connection trust still applies when sites share the daemon.
        pure
          ( [field "auth" "pubkey", ("certs", Vici.Items [pemContent leaf])],
            [field "auth" "pubkey", ("cacerts", Vici.Items (map pemContent cas))],
            Just keyId
          )
      _ -> fail "Both the local certificate and trusted CA bundle must be nonempty"
  where
    stripSuffix suffix value = fromMaybe value (BS.stripSuffix suffix value)

load :: Site -> Vici.Connection -> IO ()
load site ike = withCredentialLock (install `finally` discardUnusedKeys ike)
  where
    name = connectionName site
    install = do
      (localAuth, remoteAuth, keyId) <- loadCredentials site ike
      let encapsulation = if forceEncapsulation site then "yes" else "no"
          seconds key = field key . encodeUtf8
          idField = field "id" . encodeUtf8
          sameFamily = T.isInfixOf ":"
          remotes = case localAddress site of
            Nothing -> remoteAddresses site
            Just address -> filter ((== sameFamily address) . sameFamily) (remoteAddresses site)
          -- A further setting replaces IDR's field of the same name instead
          -- of being sent beside it.
          extend settings base =
            let extras = [(encodeUtf8 key, value) | (key, Setting value) <- M.toList (settings site)]
             in extras ++ filter ((`notElem` map fst extras) . fst) base
          -- Leave lifecycle actions to runSite. A start action tears down the
          -- tunnel on credential reload, and close/DPD restarts reuse old credentials.
          child =
            extend childSettings $
              [ textList "local_ts" (localSubnets site),
                textList "remote_ts" (remoteSubnets site),
                field "if_id_in" (BC.pack (interfaceId site)),
                field "if_id_out" (BC.pack (interfaceId site)),
                seconds "rekey_time" (childRekeyTime site)
              ]
                ++ optionalList "esp_proposals" (espProposals site)
          connection =
            extend connectionSettings $
              [ field "version" "2",
                field "mobike" "no",
                field "encap" encapsulation,
                textList "local_addrs" [fromMaybe "%any" (localAddress site)],
                textList "remote_addrs" remotes,
                seconds "rekey_time" (ikeRekeyTime site),
                seconds "dpd_delay" (dpdDelay site),
                ("local", Vici.Section (idField (localId site) : localAuth)),
                ("remote", Vici.Section (idField (remoteId site) : remoteAuth)),
                ("children", Vici.Section [(name, Vici.Section child)])
              ]
                ++ optionalList "proposals" (ikeProposals site)
          keyFile = siteFile site "key-id"
      command ike "load-conn" [(name, Vici.Section connection)]
      case keyId of
        Nothing -> removeIfExists keyFile
        Just key -> do
          file <- privateFile keyFile
          write Atomic Nothing file key
          revokeShared ike name

listSAs :: Vici.Connection -> Vici.Message -> IO [Vici.Message]
listSAs ike = Vici.stream ike "list-sas" "list-sa"

associations :: Site -> Vici.Connection -> IO [Vici.Message]
associations site ike = map (Vici.entries name) <$> listSAs ike [field "ike" name]
  where
    name = connectionName site

terminate :: Site -> Vici.Connection -> (Vici.Message -> Bool) -> IO ()
terminate site ike chosen = do
  sas <- filter chosen <$> associations site ike
  forM_ sas $ \sa -> do
    unique <- maybe (fail "VICI did not return an IKE SA identifier") pure (Vici.atom "uniqueid" sa)
    let selector = field "ike-id" unique
    -- A powered-down peer cannot acknowledge a DELETE. A failed
    -- termination is harmless only if the SA is already gone.
    (Vici.stream ike "terminate" "control-log" [selector, field "force" "yes"] >> pure ())
      `catch` \(err :: Vici.Rejected) -> do
        remaining <- listSAs ike [selector]
        unless (null remaining) $ throwIO err

unload :: Site -> Vici.Connection -> IO ()
unload site ike = withCredentialLock (withdraw `finally` revoke)
  where
    name = connectionName site
    withdraw = do
      conns <- Vici.values "conns" <$> Vici.request ike "get-conns" []
      when (name `elem` conns) $ command ike "unload-conn" [field "name" name]
      terminate site ike (const True)
      -- Charon would take a child left in another site's association for
      -- installed once clearKernel has removed its SAs.
      command ike "terminate" [field "child" name, field "timeout" "-1"]
        `catch` \(_ :: Vici.Rejected) -> pure ()
    revoke =
      revokeShared ike name `finally` do
        removeIfExists (siteFile site "key-id")
        discardUnusedKeys ike

owned :: Site -> Link -> Bool
owned site link =
  kind link == Just "xfrm"
    && case parseMaybe (.: "if_id") (info link) of
      Just (String value) -> readMaybe (T.unpack value) == expected
      Just (Number value) -> maybe False ((== value) . fromInteger) expected
      _ -> False
  where
    expected = readMaybe (interfaceId site) :: Maybe Integer

gatewayLink :: Site -> Bool -> IO ()
gatewayLink site remove = do
  entry <- optionalFile (getSymbolicLinkStatus published)
  available <- case entry of
    Just status | isSymbolicLink status -> do
      target <- getSymbolicLinkTarget published
      if target == pin then doesPathExist pin else pure False
    _ -> pure False
  unless (available || remove) $ fail ("Missing namespace for " ++ name)
  inside <- if available then find ((== xfrm) . interfaceName) <$> links ns else pure Nothing
  outside <- find ((== staging) . interfaceName) <$> links []
  forM_ (catMaybes [inside, outside]) $ \link ->
    unless (owned site link) $ fail ("Refusing to change unrelated interface " ++ interfaceName link)
  if remove
    then do
      forM_ inside $ \_ -> inMesh ["link", "del", "dev", xfrm]
      forM_ outside $ \_ -> ip ["link", "del", "dev", staging]
    else do
      networks <- S.fromList <$> traverse (\prefix -> maybe (fail "Invalid remote subnet") pure (parsePrefix prefix)) (remoteSubnets site)
      forM_ networks $ \prefix -> guardRoute "replace" prefix
      case inside of
        Just _ -> pure ()
        Nothing -> do
          when (null outside) $ ip ["link", "add", "name", staging, "type", "xfrm", "if_id", interfaceId site]
          ip ["link", "set", "dev", staging, "netns", namespace, "name", xfrm]
      inMesh ["link", "set", "dev", xfrm, "up"]
      forM_ networks $ \prefix ->
        inMesh [family prefix, "route", "replace", show prefix, "dev", xfrm, "metric", "50", "proto", protocol]
      -- Leave the reject routes in place on stop. On reconfiguration,
      -- retire only the prefixes withdrawn from this namespace.
      installed <- routes ns "unreachable" protocol guardMetric
      forM_ installed $ \(prefix, _) ->
        unless (prefix `S.member` networks) $ guardRoute "del" prefix
  where
    name = siteName site
    namespace = "idr-mesh-" ++ name
    staging = "ix" ++ drop 2 (interfaceId site)
    pin = "/run/idr-mesh-netns" </> name </> "namespace"
    published = "/run/netns" </> namespace
    ns = ["-n", namespace]
    inMesh args = ip (ns ++ args)
    guardRoute op prefix =
      inMesh [family prefix, "route", op, "unreachable", show prefix, "metric", show guardMetric, "proto", protocol]

clearKernel :: Site -> IO ()
clearKernel site = callChild "idr-ipsec-clear-xfrm" [interfaceId site]

runSite :: Site -> IO ()
runSite site = do
  removeIfExists ready
  Vici.withConnection $ \ike -> do
    -- A killed daemon can lose its VICI inventory before its ESP SAs expire.
    unload site ike
    clearKernel site
    gatewayLink site False
    load site ike
    Metrics.withReporter (metrics site) $ \begin -> watch begin ike 0
  where
    ready = siteFile site "ready"
    name = connectionName site
    children sas =
      [ child
      | sa <- sas,
        (_, Vici.Section child) <- Vici.entries "child-sas" sa,
        Vici.atom "name" child == Just name
      ]
    -- Charon keeps a rekeyed child for late packets.
    carried cs =
      [ state
      | child <- cs,
        Just state <- [Vici.atom "state" child],
        state `notElem` ["DELETING", "DELETED"]
      ]
    -- An IKEv2 responder selects a child from the association's own
    -- connection. A certificate initiator can reuse another site's IKE.
    canShare = case credentials site of
      PSK _ -> False
      Certificate {} -> initiate site
    idle sa =
      Vici.atom "state" sa == Just "ESTABLISHED"
        && all (\queue -> null (Vici.values queue sa)) ["tasks-queued", "tasks-active", "tasks-passive"]
    closesUnused = or [BC.any (`elem` ['1' .. '9']) time | Just (Setting (Vici.Atom time)) <- [M.lookup "inactivity" (childSettings site)]]
    watch :: IO (Metrics.Sample -> IO ()) -> Vici.Connection -> Int -> IO ()
    watch begin ike !cooldown = do
      report <- begin
      sas <- associations site ike
      let local = children sas
          states = carried local
          vacant = null states && all idle sas
          -- With an inactivity timeout, a tunnel opens only with its
          -- association: charon does not say why the child is gone.
          resting = closesUnused && vacant && not (null sas)
          attempt = initiate site && cooldown == 0 && vacant && not resting
      if "INSTALLED" `elem` states || resting then touch ready else removeIfExists ready
      -- The child filter still returns every IKE. Reuse the initiation
      -- check and keep the previous sample between checks of a shared IKE.
      observed <-
        if attempt
          then do
            events <- listSAs ike [field "child" name]
            pure (children [sa | event <- events, (_, Vici.Section sa) <- event])
          else pure local
      let complete = attempt || not canShare || resting || not (null local)
          opening = attempt && null (carried observed)
      when opening $ do
        -- With charon's reuse_ikesa off, each attempt opens another association.
        when (length sas > 1) $ terminate site ike (null . Vici.entries "child-sas")
        command ike "initiate" [field "ike" name, field "child" name, field "timeout" "-1"]
          `catch` \(err :: Vici.Rejected) -> hPutStrLn stderr (displayException err)
      report (Metrics.Sample (initiate site && not resting) opening (if complete then Just observed else Nothing))
      threadDelay 1000000
      watch begin ike (if attempt then 9 else max 0 (cooldown - 1))

run :: String -> FilePath -> IO ()
run "identities" profile = Identity.validate profile
run action profile = do
  site <- readProfile profile
  case action of
    "run" -> runSite site
    "reload" -> Vici.withConnection $ \ike -> do
      load site ike
      -- A pending negotiation keeps the trust it started with. runSite then
      -- initiates with the new one.
      terminate site ike ((== Just "CONNECTING") . Vici.atom "state")
    "stop" -> do
      removeIfExists (siteFile site "ready")
      gatewayLink site True
        `finally` (Vici.withConnectionIfAvailable (unload site) `finally` clearKernel site)
    _ -> fail ("Unknown IPsec VPN action " ++ action)
