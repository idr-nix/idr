{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Admission runs on the host, using its mesh credentials. A root controller
-- inside a workload network namespace can request a turn over the Unix socket.
module IDR.Mesh.Rolling.Turn
  ( Action (..),
    Request (..),
    Reply (..),
    Witness (..),
    call,
    serve,
    validOperation,
  )
where

import Control.Exception (bracket)
import Control.Monad (guard, unless)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAlphaNum, isAscii)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import IDR.Mesh.Common (describe, readState, trySync)
import IDR.Mesh.Duration (secondsValue)
import IDR.Mesh.Etcd qualified as E
import IDR.Mesh.Etcd.Types (revisionNumber)
import IDR.Mesh.Identity
import IDR.Mesh.Instance qualified as Instance
import IDR.Mesh.Inventory qualified as I
import IDR.Mesh.Namespace qualified as NS
import IDR.Mesh.Netd qualified as Netd
import IDR.Mesh.PublicKey
import IDR.Mesh.Readiness qualified as H
import MAlonzo.Code.IDR.Mesh.Foreign qualified as Proof
import Network.Socket
import Network.Socket.ByteString qualified as S
import System.FilePath ((</>))
import System.IO (hFlush, stdin, stdout)
import System.Timeout (timeout)

-- ObserveSingleton issues a quorum-read witness. BeginDrain can use one
-- observed locally for at least the registration TTL. FinishDrain requires
-- a new invocation's successful readiness report.
data Action = Acquire | Confirm | Release | ObserveSingleton | BeginDrain | ValidateDrain | FinishDrain
  deriving (Eq, Show, Generic)

instance ToJSON Action

instance FromJSON Action

data Request = Request
  { action :: Action,
    workload :: NS.Workload,
    operation :: Text,
    invocation :: Text,
    witness :: Maybe Text
  }
  deriving (Generic)

instance ToJSON Request

instance FromJSON Request

data Witness = Witness {signature :: Text, seconds :: Integer} deriving (Eq, Show, Generic)

instance ToJSON Witness

instance FromJSON Witness

data Reply = Granted {singleton :: Bool} | Waiting String (Maybe Witness) | Failed String
  deriving (Show, Generic)

instance ToJSON Reply

instance FromJSON Reply

validOperation :: Text -> Bool
validOperation s = not (T.null s) && T.length s <= 192 && T.all (\c -> isAscii c && (isAlphaNum c || c `elem` ("._:-" :: String))) s

socketFile :: FilePath
socketFile = "/run/idr-mesh-turn.sock"

call :: Request -> IO Reply
call request = do
  result <- timeout 65000000 . trySync $ bracket (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
    connect sock (SockAddrUnix socketFile)
    S.sendAll sock (BL.toStrict (encode request))
    shutdown sock ShutdownSend
    bytes <- Netd.receiveAll sock
    either fail pure (eitherDecodeStrict' bytes)
  pure $ case result of
    Just (Right answer) -> answer
    Just (Left err) -> Failed (describe err)
    Nothing -> Failed "The host did not answer the turn request"

-- systemd gives this one-shot worker an already accepted root-only socket.
serve :: FilePath -> IO ()
serve clusters = do
  reply <- trySync $ do
    bytes <- BS.hGet stdin 8193
    unless (BS.length bytes <= 8192) (fail "Oversized turn request")
    req <- either fail pure (eitherDecodeStrict' bytes)
    unless (validOperation (operation req)) (fail "Invalid turn operation ID")
    unless (action req `elem` [Acquire, Confirm, Release, ObserveSingleton] || lowerHex 32 (invocation req)) $
      fail "Invalid systemd invocation ID"
    inventory <- I.services <$> I.readInventory
    let unit = NS.serviceName (workload req)
    registered <- readState Instance.registeredVersion (Instance.registeredDirectory </> unit)
    status <- Netd.readStatus unit
    case (Map.lookup unit inventory, registered, status) of
      (Just service, Just ident, Just local) -> do
        registry <- Instance.readClusters clusters
        let prefix = I.ipv6Prefix service
        cluster <- maybe (fail "Mesh cluster no longer selected") pure (Map.lookup prefix registry)
        E.withMeshEtcd (Instance.server cluster) $ \client ->
          perform client req service ident (Netd.publicKey local) (toInteger (secondsValue (Instance.leaseTTL cluster)))
      _ | action req == Release -> pure (Granted False)
      _ -> pure (Waiting "Waiting for local mesh registration" Nothing)
  BL.hPut stdout (encode (either (Failed . describe) id reply))
  hFlush stdout

data Registration = Registration {key :: PublicKey, managed :: Bool}

instance FromJSON Registration where
  parseJSON = withObject "mesh instance" $ \o -> Registration <$> o .: "publicKey" <*> o .:? "healthChecked" .!= False

data Member = Member {memberId :: InstanceId, registration :: Registration, record :: E.Entry}

data Ticket = Ticket
  { oldInstance :: InstanceId,
    oldKey :: PublicKey,
    operationId :: Text,
    oldInvocation :: Text,
    mode :: Text,
    one :: Bool
  }
  deriving (Eq)

instance FromJSON Ticket where
  parseJSON = withObject "service turn" $ \o -> do
    v <- o .: "version"
    unless (v == (1 :: Int)) (fail "Unsupported turn format")
    Ticket <$> o .: "instance" <*> o .: "publicKey" <*> o .: "operation" <*> o .: "invocation" <*> o .: "mode" <*> o .: "singleton"

instance ToJSON Ticket where
  toJSON t =
    object
      [ "version" .= (1 :: Int),
        "instance" .= oldInstance t,
        "publicKey" .= oldKey t,
        "operation" .= operationId t,
        "invocation" .= oldInvocation t,
        "mode" .= mode t,
        "phase" .= (if mode t == "restart" then "draining" else "held" :: Text),
        "singleton" .= one t
      ]

sameEntry :: E.Entry -> E.Compare
sameEntry e = E.Modified (E.entryKey e) (E.entryRevision e)

-- Missing or malformed registered members never count as available capacity.
membersOf :: Text -> [E.Entry] -> IO [Member]
membersOf prefix = traverse parse
  where
    parse e = do
      ident <- maybe (fail "Invalid instance key") (either fail pure . parseInstanceId) (T.stripPrefix prefix (E.entryKey e))
      r <- either fail pure (eitherDecodeStrict' (E.entryValue e))
      unless (isJust (E.entryLease e)) (fail "Unleased mesh registration")
      pure (Member ident r e)

-- Never round the minimum down or the maximum up.
required :: I.Availability -> Integer -> Integer
required policy total = case policy of
  I.AtLeast (I.Count n) -> n
  I.AtLeast (I.Percentage p) -> (total * p + 99) `div` 100
  I.AtMostUnavailable (I.Count n) -> max 0 (total - n)
  I.AtMostUnavailable (I.Percentage p) -> total - total * p `div` 100

-- Only an explicit report for this registration and invocation can
-- establish that a restart removes no capacity.
observation :: (Text -> Maybe E.Entry) -> MeshPrefix -> ServiceId -> Member -> Maybe (E.Entry, H.Report)
observation get prefix service member = do
  guard (managed reg)
  evidence <- get (H.healthKey prefix service ident)
  report <- decodeStrict' (E.entryValue evidence)
  guard (E.entryLease evidence == E.entryLease (record member) && H.owner report == key reg)
  pure (evidence, report)
  where
    reg = registration member
    ident = memberId member

-- Returns the exact evidence that this replica can take new work.
readyEvidence :: (Text -> Maybe E.Entry) -> MeshPrefix -> ServiceId -> Member -> Maybe ([E.Entry], Text)
readyEvidence get prefix service member = do
  (evidence, report) <- observation get prefix service member
  guard (H.eligible (H.readiness report))
  inv <- H.invocation report
  pure ([record member, evidence], inv)

perform :: E.Client -> Request -> I.Service -> InstanceId -> PublicKey -> Integer -> IO Reply
perform client req local self own ttl = do
  let prefix = I.ipv6Prefix local
      service = I.id local
      scope = servicePrefix prefix service
      instances = scope <> "instances/"
      healths = scope <> "health/"
      turn = H.restartKey prefix service
      epoch = membershipKey prefix service
  (rev, (regs, health, held, memberEpoch)) <-
    E.readSnapshot client ((,,,) <$> E.prefix instances <*> E.prefix healths <*> E.point turn <*> E.point epoch)
  members <- membersOf instances regs
  let ownMember = find (\m -> memberId m == self && key (registration m) == own) members
      records = Map.fromList [(E.entryKey e, e) | e <- health]
      available = readyEvidence (`Map.lookup` records) prefix service
      others = filter ((/= self) . memberId) members
      compareTurn = maybe (E.Missing turn) sameEntry held
      ticket = held >>= decodeStrict' . E.entryValue
      mine t = oldInstance t == self && oldKey t == own && operationId t == operation req
      hasTurn = maybe False mine ticket
      raced = Waiting "Turn or membership changed" Nothing
      write conditions changes onSuccess = maybe raced (const onSuccess) <$> E.transaction client (compareTurn : conditions) changes
      clear conditions = write conditions [E.Delete turn] (Granted False)
  case action req of
    Release ->
      if hasTurn then clear [] else pure (Granted False)
    _ -> case ownMember of
      Nothing -> pure (Waiting "Local registration changed" Nothing)
      Just ours -> do
        let ownEntry = record ours
            lease = E.entryLease ownEntry
            exact = sameEntry ownEntry
            holderOK = maybe True (const hasTurn) held
            heldByOther = Waiting "Another operation holds the service turn" Nothing
            store t conditions = write (exact : conditions) [E.Put turn (BL.toStrict (encode t)) lease] (Granted (one t))
            newTicket kind single = Ticket self own (operation req) (invocation req) kind single
            newMaintenance = newTicket "maintenance" False
            checkedPrefixes = map (`E.PrefixThrough` rev) [instances, healths]
            -- Range checks fence additions and changes. Exact comparisons
            -- also fence deletions of the reports we relied on.
            restart single conditions =
              store (newTicket "restart" single) (conditions ++ checkedPrefixes)
            -- A missing stamp can occur when the last claimant left. Establish
            -- a new one on this instance's lease before timing the interval.
            singletonProof use = case memberEpoch of
              Nothing -> do
                _ <- E.transaction client (exact : E.Missing epoch : checkedPrefixes) [E.Put epoch "" lease]
                pure raced
              Just stamp -> do
                let token = T.pack (show (E.clusterId client)) <> "/" <> T.pack (show (revisionNumber (E.entryRevision stamp)))
                    evidence = Witness token ttl
                -- A sole replica keeps serving while it observes its
                -- membership; a drain would withdraw the only instance.
                if use && witness req == Just token
                  then restart True [sameEntry stamp]
                  else pure (Waiting "Observing singleton membership" (Just evidence))
            -- A replica's own restart turn, left by an earlier operation whose
            -- replacement never became ready, passes to its next restart: a
            -- fix or rollback must not wait for itself.
            ownRestart t = oldInstance t == self && oldKey t == own && mode t == "restart"
            recovery = do
              (e, report) <- observation (`Map.lookup` records) prefix service ours
              guard (H.invocation report == Just (invocation req) && H.state (H.readiness report) == "unready")
              pure e
            needed = required (I.availability local) (toInteger (length members))
            admission
              | not (holderOK || maybe False ownRestart ticket) = pure heldByOther
              | Just e <- recovery = restart False [sameEntry e]
              | null others && needed == 0 = singletonProof True
              | Just evidence <- Proof.witnesses () needed (map (fmap fst . available) others) =
                  restart False (map sameEntry (concat evidence))
              | otherwise = pure (Waiting ("Restart needs " ++ show needed ++ " other ready replicas") Nothing)
        case action req of
          ObserveSingleton | null others -> singletonProof False
          ObserveSingleton -> pure (Granted False)
          Acquire | holderOK -> store newMaintenance []
          Acquire -> pure heldByOther
          Confirm | hasTurn, Just t <- ticket, mode t /= "restart" -> store t []
          Confirm -> pure (Waiting "The requested turn has no current grant" Nothing)
          BeginDrain -> admission
          ValidateDrain | hasTurn, Just t <- ticket, mode t == "restart", oldInvocation t == invocation req -> admission
          ValidateDrain -> pure (Waiting "The granted restart turn has expired" Nothing)
          FinishDrain ->
            case available ours of
              Just (evidence, newInvocation) | newInvocation == invocation req ->
                case ticket of
                  Just t | ownRestart t && oldInvocation t /= newInvocation -> clear (map sameEntry evidence)
                  _ | not hasTurn -> pure (Granted False)
                  _ -> pure (Waiting "The requested invocation has not been replaced" Nothing)
              _ -> pure (Waiting "Waiting for the replacement's published readiness" Nothing)
