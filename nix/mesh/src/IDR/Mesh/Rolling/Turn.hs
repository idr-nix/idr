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

data Registration = Registration {key :: PublicKey, managed :: Bool, reservations :: Bool}

instance FromJSON Registration where
  parseJSON = withObject "mesh instance" $ \o ->
    Registration <$> o .: "publicKey" <*> o .:? "healthChecked" .!= False <*> o .:? "restartReservations" .!= False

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
      slot = H.reservationKey prefix service
      epoch = membershipKey prefix service
  (rev, (regs, health, turns, memberEpoch)) <-
    E.readSnapshot client ((,,,) <$> E.prefix instances <*> E.prefix healths <*> E.prefix turn <*> E.point epoch)
  members <- membersOf instances regs
  let decodeTurn e = do
        t <- either fail pure (eitherDecodeStrict' (E.entryValue e))
        unless (E.entryKey e == turn || (mode t == "restart" && E.entryKey e == slot (oldInstance t))) $
          fail "Invalid restart reservation"
        pure (oldInstance t, (e, t))
  held <- Map.fromList <$> traverse decodeTurn turns
  unless (Map.size held == length turns) (fail "Duplicate restart reservation")
  let ownMember = find (\m -> memberId m == self && key (registration m) == own) members
      records = Map.fromList [(E.entryKey e, e) | e <- health]
      available = readyEvidence (`Map.lookup` records) prefix service
      others = filter ((/= self) . memberId) members
      reserved m = Map.member (memberId m) held
      ticket = Map.lookup self held
      mine t = oldKey t == own && operationId t == operation req
      ownHealth = ownMember >>= observation (`Map.lookup` records) prefix service
      healthKey = H.healthKey prefix service self
      publish h = E.Put healthKey (BL.toStrict (encode h))
      raced = Waiting "Turn or membership changed" Nothing
      write conditions changes onSuccess = maybe raced (const onSuccess) <$> E.transaction client conditions changes
      clear e conditions = write (sameEntry e : conditions) [E.Delete (E.entryKey e)] (Granted False)
      cancel e t
        | E.entryKey e == slot self,
          Just (sample, h) <- ownHealth,
          H.invocation h == Just (oldInvocation t),
          H.state (H.readiness h) == "draining" =
            let restored = h {H.readiness = (H.readiness h) {H.state = "ready"}}
             in write [sameEntry e, sameEntry sample] [E.Delete (E.entryKey e), publish restored (E.entryLease sample)] (Granted False)
        -- A passing sample may have appeared since the snapshot and
        -- been published as draining. It must be restored on release.
        | E.entryKey e == slot self = clear e [E.PrefixThrough healthKey rev]
        | otherwise = clear e []
  case action req of
    Release -> case ticket of
      Just (e, t) | mine t -> cancel e t
      _ -> pure (Granted False)
    _ -> case ownMember of
      Nothing -> pure (Waiting "Local registration changed" Nothing)
      Just ours -> do
        let ownEntry = record ours
            lease = E.entryLease ownEntry
            exact = sameEntry ownEntry
            heldByOther = Waiting "Another operation holds the service turn" Nothing
            -- An admission since the snapshot can withdraw a witness whose
            -- health still passes. A release can only free capacity.
            store path t conditions =
              let mask = case ownHealth of
                    Just (_, h)
                      | path == slot self,
                        let withdrawn = H.withdraw (oldInvocation t) h,
                        withdrawn /= h ->
                          [publish withdrawn lease]
                    _ -> []
               in write (exact : E.PrefixThrough turn rev : conditions) (E.Put path (BL.toStrict (encode t)) lease : mask) (Granted (one t))
            newTicket kind single = Ticket self own (operation req) (invocation req) kind single
            maintenance = store turn (newTicket "maintenance" False) (maybe [] (pure . sameEntry . fst) ticket)
            checkedPrefixes = map (`E.PrefixThrough` rev) [instances, healths]
            total = toInteger (length members)
            needed = required (I.availability local) total
            -- Keep the exclusive key while a member only knows that protocol.
            -- A repair costs no additional availability but still takes a slot.
            slots = max 1 (total - needed)
            capacity
              | all (reservations . registration) members = maybe slots (min slots) (I.maxConcurrentRestarts local)
              | otherwise = 1
            otherTurns = Map.delete self held
            ownRestart t = oldKey t == own && mode t == "restart"
            exclusive = any ((== turn) . E.entryKey . fst) otherTurns
            full = toInteger (Map.size otherTurns) >= capacity
            target = case ticket of
              Just (e, _) -> E.entryKey e
              Nothing | capacity == 1 -> turn
              Nothing -> slot self
            -- Range checks fence additions and changes. Exact comparisons
            -- also fence deletions of the reports we relied on.
            restart single conditions = case ticket of
              -- The quorum read itself validates the existing reservation.
              -- Rewriting it would invalidate other simultaneous validations.
              Just (e, t) | mine t && oldInvocation t == invocation req && one t == single && E.entryLease e == lease -> pure (Granted single)
              _ -> store target (newTicket "restart" single) (conditions ++ checkedPrefixes)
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
            recovery = do
              (e, report) <- ownHealth
              guard (H.invocation report == Just (invocation req) && H.state (H.readiness report) == "unready")
              pure e
            admission
              | exclusive || any (not . ownRestart . snd) ticket = pure heldByOther
              -- A rollback can lower the limit below the number of unready
              -- replacements. Each can still repair itself in its own slot.
              | full, Just (previous, _) <- ticket, Just e <- recovery = restart False [sameEntry previous, sameEntry e]
              | full = pure heldByOther
              | Just e <- recovery = restart False [sameEntry e]
              | null others && needed == 0 = singletonProof True
              | Just evidence <- Proof.witnesses () () reserved (fmap fst . available) needed others =
                  restart False (map sameEntry (concat evidence))
              | otherwise = pure (Waiting ("Restart needs " ++ show needed ++ " other ready replicas") Nothing)
        case action req of
          ObserveSingleton | null others -> singletonProof False
          ObserveSingleton -> pure (Granted False)
          Acquire | Map.null held -> maintenance
          Acquire | Just (_, t) <- ticket, mine t, mode t == "maintenance" -> maintenance
          Acquire -> pure heldByOther
          Confirm | Just (_, t) <- ticket, mine t, mode t == "maintenance" -> maintenance
          Confirm -> pure (Waiting "The requested turn has no current grant" Nothing)
          BeginDrain -> admission
          ValidateDrain | Just (e, t) <- ticket, mine t, ownRestart t, oldInvocation t == invocation req, E.entryLease e == lease -> admission
          ValidateDrain -> pure (Waiting "The granted restart turn has expired" Nothing)
          FinishDrain ->
            case available ours of
              Just (evidence, newInvocation) | newInvocation == invocation req ->
                case ticket of
                  Just (e, t) | ownRestart t && oldInvocation t /= newInvocation -> clear e (map sameEntry evidence)
                  Just (_, t) | mine t -> pure (Waiting "The requested invocation has not been replaced" Nothing)
                  _ -> pure (Granted False)
              _ -> pure (Waiting "Waiting for the replacement's published readiness" Nothing)
