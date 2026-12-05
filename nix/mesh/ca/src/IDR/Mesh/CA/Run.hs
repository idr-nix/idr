{-# LANGUAGE OverloadedStrings #-}

-- As root, at each start and reload of a service that issues certificates,
-- and each day: gathers what the instance knows of the shared CA, lets the
-- kernel decide, proposes what it decided, and issues each certificate.
module IDR.Mesh.CA.Run (certificates, report) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (Value, eitherDecodeStrict', encode)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (find, nub, sortOn)
import Data.Maybe (isJust, listToMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Clock (getMonotonicTime)
import IDR.Common.Certificate (Certificate, fingerprint, fingerprintText, parseFingerprint, pem)
import IDR.Common.File
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Proposal (Proposal), Revision, Stored (Stored), otherVersion)
import IDR.Common.Process (filterBytes)
import IDR.Common.State (readJson)
import IDR.Mesh.CA.OpenSSL
import IDR.Mesh.CA.Settings
import IDR.Mesh.CA.State
import IDR.Mesh.CA.Types qualified as K
import IDR.Mesh.CA.Value
import MAlonzo.Code.IDR.Mesh.CA.Foreign qualified as Kernel
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.Posix.Files (setFileMode, setOwnerAndGroup)
import System.Posix.User (getGroupEntryForName, groupID)
import System.Timeout (timeout)

-- What one run works with.
data Run = Run
  { settings :: Settings,
    stage :: Private,
    secret' :: Passphrase,
    -- The SHA-256 of the passphrase.
    under :: Text
  }

statePath :: Run -> FilePath
statePath = state . settings

certificates :: FilePath -> IO ()
certificates directory = do
  configured <- readJson (directory </> "certificates.json")
  -- The mesh prepares the files of the service's mesh and ID as the workload
  -- starts. A reload before then, as after a deployment moved the service to
  -- another mesh or ID, which restarts the workload, changes nothing.
  prepared <- doesDirectoryExist (takeDirectory (proposal configured))
  if prepared
    then begin configured >>= reconcile looks
    else logLine "The mesh has not prepared this service's mesh and ID yet; the certificates stay as they are"

-- Only root enters the state. That of another mesh or service ID, whose
-- instances elsewhere may still use its CA, is not this service's.
begin :: Settings -> IO Run
begin configured = do
  let home = state configured
      unitState = takeDirectory home
  forM_ [takeDirectory unitState, unitState, home, casDirectory home, leavesDirectory home] (directory 0o700)
  directory 0o700 (takeDirectory (issuedDirectory configured))
  -- Those of the group read the issued files, and only they enter.
  case group configured of
    Nothing -> directory 0o700 (issuedDirectory configured)
    Just name -> do
      entry <- getGroupEntryForName (T.unpack name)
      createDirectoryIfMissing True (issuedDirectory configured)
      setOwnerAndGroup (issuedDirectory configured) 0 (groupID entry)
      setFileMode (issuedDirectory configured) 0o750
  others <- filter (/= takeFileName home) <$> listIfPresent unitState
  forM_ others (removePathForcibly . (unitState </>))
  -- Beside where the proposal goes: the state may be on another filesystem.
  privateState <- private (drafts configured)
  -- The passphrase as of this run, which a deployment may replace meanwhile:
  -- its first line, all that OpenSSL reads of it.
  phrase <- BC.takeWhile (/= '\n') <$> readRegularFile (secret configured)
  -- OpenSSL reads at most 1023 bytes, up to a NUL: a longer or NUL-cut line
  -- would open what a shorter one does.
  when (BC.null phrase || BC.length phrase > 1023 || BC.elem '\0' phrase) $
    fail "caSecret's first line must hold the passphrase: 1 to 1023 bytes, without NUL"
  -- In memory only, for this run and those that follow until a reboot: the
  -- state is kept across boots, and the passphrase is no part of it.
  let memory = "/run/idr-mesh-ca" </> T.unpack (unit configured) </> takeFileName home
      copy = memory </> "passphrase"
  forM_ [takeDirectory (takeDirectory memory), takeDirectory memory, memory] (directory 0o700)
  removeIfExists (home </> "passphrase")
  privateFile copy >>= \f -> write Atomic (Just 0o600) f phrase
  pure (Run configured privateState (passphrase copy) (T.pack (show (hash phrase :: Digest SHA256))))
  where
    directory mode path = createDirectoryIfMissing True path >> setFileMode path mode

-- The shared value as the mesh delivered it.
data Observed
  = Absent
  | Damaged (Maybe Revision)
  | Valid Revision CaValue

-- With the bytes it was read from.
observe :: Settings -> IO (Observed, Maybe ByteString)
observe configured = do
  raw <- readOptionalFile (current configured)
  pure . (,raw) $ case raw of
    Nothing -> Absent
    -- One of another version, as while the mesh is of another version than
    -- this program, is as none.
    Just bytes | otherVersion bytes -> Absent
    Just bytes -> case eitherDecodeStrict' bytes of
      Left _ -> Damaged Nothing
      Right (Stored revision' content) -> maybe (Damaged (Just revision')) (Valid revision') (parseValue content)

revisionOf :: Observed -> Maybe Revision
revisionOf Absent = Nothing
revisionOf (Damaged revision') = revision'
revisionOf (Valid revision' _) = Just revision'

-- Waits up to 30 seconds for the shared value to change from what was read.
settle :: Settings -> Maybe ByteString -> IO ()
settle configured before = go (60 :: Int)
  where
    go 0 = pure ()
    go n = do
      now <- readOptionalFile (current configured)
      unless (now /= before) (threadDelay 500000 >> go (n - 1))

-- How often a run looks at the shared value after its first look.
looks :: Int
looks = 3

-- With the looks that may follow this one.
reconcile :: Int -> Run -> IO ()
reconcile further run = do
  reliedBefore <- readOptionalFile (relied (settings run))
  holding <- readHolding (statePath run)
  adoptedRaw <- readAdopted (statePath run)
  -- Without a CA yet, as on a first start, the instance waits for the shared
  -- CA, if there is one, rather than make another.
  when (null holding && further == looks) $ readOptionalFile (current (settings run)) >>= \raw -> when (raw == Nothing) (settle (settings run) Nothing)
  (observed, raw) <- observe (settings run)
  let adoptedValue = adoptedRaw >>= parseValue
  opened <- case observed of
    Valid _ value -> openCurrent run value
    _ -> pure Nothing
  facts <- case observed of
    Absent -> pure (K.Facts K.Missing (generation <$> adoptedValue) False [] False False)
    Damaged _ -> pure (K.Facts K.Corrupt (generation <$> adoptedValue) False [] False False)
    Valid _ value -> gather run holding adoptedValue value opened
  -- Whether the run proposed a value, and whether it then left issuing to
  -- the look after it.
  (proposed, deferred) <- case Kernel.decide facts of
    K.ProposeAdopted -> case (adoptedRaw, adoptedValue) of
      (Just original, Just value) -> do
        propose run (revisionOf observed) original
        (True, False) <$ issueHeld run holding (Just value)
      _ -> first' holding raw (revisionOf observed)
    K.Bootstrap -> first' holding raw Nothing
    K.Repair -> first' holding raw (revisionOf observed)
    K.Maintain remove rekey | Valid revision' value <- observed -> do
      ca <- currentCa run holding value opened
      settleOn run holding value ca opened
      when (remove || rekey) $ do
        sealed <- if rekey then rekeyed value <$> seal (secret' run) (snd ca) else pure value
        propose run (Just revision') (renderValue (if remove then pruned sealed else sealed))
      (remove || rekey, False) <$ issue run (limits value) ca (chainOf value 0)
    K.Rotate signer | Valid revision' value <- observed -> do
      issuer <-
        if signer == 0
          then do
            ca <- currentCa run holding value opened
            settleOn run holding value ca opened
            pure ca
          else heldAt holding value signer
      -- Its names too: instances of a service may have certificates for names
      -- of their own, which a CA for this one's names alone would end.
      let allowed = widened (limit (settings run)) (limitOf value)
      (next, key) <- newCa (unit (settings run)) allowed
      crossed <- withSigning (statePath run </> "work") issuer (\signing -> crossSign signing allowed next)
      sealed <- seal (secret' run) key
      hold (statePath run) (Held next key (under run) (generation value + 1) allowed)
      propose run (Just revision') (renderValue (rotated value next sealed allowed crossed signer))
      -- Until the value changes.
      (True, False) <$ issue run (limits value) issuer (chainOf value signer)
    K.Wait issuer | Valid _ value <- observed -> do
      logLine "caSecret opens no key of the current CA; issuing with an older CA that applications still trust, until this instance gets the newer passphrase"
      ca <- heldAt holding value issuer
      (False, False) <$ issue run (limits value) ca (chainOf value issuer)
    K.Unlisted -> do
      logLine "caSecret opens no key of the shared CA, and the instance holds none of its CAs; issuing with a CA of its own, which applications do not trust"
      (ca, allowed) <- own run holding 0
      (False, False) <$ issue run [allowed] ca []
    -- The kernel decides these only for a valid value.
    _ -> fail "The CA kernel decided on a value it was not given"
  -- What this run proposed is stored a moment later, and what another
  -- instance proposed, or what the peers rely on, may be meanwhile: nothing
  -- starts this again for a
  -- change during the run, so it looks once more itself, and then issues
  -- with the value as it is stored.
  when again $ do
    when proposed (settle (settings run) raw)
    now <- readOptionalFile (current (settings run))
    reliedNow <- readOptionalFile (relied (settings run))
    -- A value that was not stored in that time is not waited for again: the
    -- last look issues with what there is.
    let left = if proposed && now == raw then 0 else further - 1
    when (now /= raw || reliedNow /= reliedBefore || deferred) (reconcile left run)
  where
    again = further > 0
    -- Settles from the value that the kernel decided on.
    first' holding before replaces = do
      -- A CA's key is sealed only under the passphrase that created it.
      (ca, allowed) <- own run (filter ((== under run) . heldUnder) holding) 1
      sealed <- seal (secret' run) (snd ca)
      propose run replaces (renderValue (first (fst ca) sealed allowed))
      -- When instances propose at once, one CA is stored, which all of them
      -- then issue with.
      if again
        then pure (True, True)
        else (True, False) <$ issue run [allowed] ca []

-- The kernel's facts about a valid value.
gather :: Run -> [Held] -> Maybe CaValue -> CaValue -> Maybe Text -> IO K.Facts
gather run holding adoptedValue value opened = do
  let holdings = map (holdingOf run holding) (cas value)
  let openable = isJust opened || listToMaybe holdings `notElem` [Nothing, Just K.NotHeld]
  ending <- if openable then not <$> validFor 31536000 (top value) else pure False
  -- A CA that may not sign for a name of the service is replaced as one that
  -- expires is.
  let expiring = ending || (openable && lacks (limit (settings run)) (limitOf value))
  reliedOn <- readOptionalFile (relied (settings run))
  let reliedFingerprints = maybe [] (either (const []) id . eitherDecodeStrict') reliedOn :: [Text]
  pure
    K.Facts
      { K.stored = K.Present (generation value) (lineage value),
        K.adopted = generation <$> adoptedValue,
        K.opensCurrent = isJust opened,
        K.holdings = holdings,
        K.expiring = expiring,
        K.relied = fingerprintText (fingerprint (top value)) `elem` reliedFingerprints
      }

holdingOf :: Run -> [Held] -> Certificate -> K.Holding
holdingOf run holding ca = case find ((== fingerprint ca) . fingerprint . heldCa) holding of
  Nothing -> K.NotHeld
  Just h -> if heldUnder h == under run then K.HeldSame else K.HeldOther

-- The current CA's key that the passphrase opens, if any.
openCurrent :: Run -> CaValue -> IO (Maybe Text)
openCurrent run value = go (keys value)
  where
    go [] = pure Nothing
    go (encrypted : rest) = do
      key <- unlock (secret' run) encrypted
      fits <- maybe (pure False) (belongs (top value)) key
      if fits then pure key else go rest

-- The current CA with its key, which the kernel proved that the instance can
-- open, and the passphrase hash it holds it under.
currentCa :: Run -> [Held] -> CaValue -> Maybe Text -> IO (Certificate, Text)
currentCa _ holding value opened = case opened of
  Just key -> pure (top value, key)
  Nothing -> heldAt holding value 0

-- The instance adopts the value: it holds its current CA, and forgets the
-- CAs that the value no longer lists, but for proposals that may still win.
settleOn :: Run -> [Held] -> CaValue -> (Certificate, Text) -> Maybe Text -> IO ()
settleOn run holding value (ca, key) opened = do
  let previous = find ((== fingerprint ca) . fingerprint . heldCa) holding
      passphrase' = if isJust opened then under run else maybe (under run) heldUnder previous
  hold (statePath run) (Held ca key passphrase' (generation value) (limitOf value))
  adopt (statePath run) (renderValue value)
  let listed = map fingerprint (cas value)
  for_ holding $ \h ->
    when (fingerprint (heldCa h) `notElem` listed && heldFor h <= generation value) $
      forget (statePath run) (heldCa h)

heldAt :: [Held] -> CaValue -> Integer -> IO (Certificate, Text)
heldAt holding value position =
  case find ((== fingerprint ca) . fingerprint . heldCa) holding of
    Just h -> pure (heldCa h, heldKey h)
    Nothing -> fail "The CA kernel chose a CA that the instance does not hold"
  where
    ca = cas value !! fromInteger position

-- A CA of the instance's own, with the names that it may sign for: the
-- newest it holds, or a new one.
own :: Run -> [Held] -> Integer -> IO ((Certificate, Text), Maybe [Text])
own run holding for = case sortOn (Down . heldFor) holding of
  h : _ -> pure ((heldCa h, heldKey h), heldLimit h)
  [] -> do
    let allowed = limit (settings run)
    (ca, key) <- newCa (unit (settings run)) allowed
    hold (statePath run) (Held ca key (under run) for allowed)
    pure ((ca, key), allowed)

-- Whether a CA with a limit may not sign for a wanted name. One without a
-- limit signs for any, and stays until it is replaced for another reason.
lacks :: Maybe [Text] -> Maybe [Text] -> Bool
lacks _ Nothing = False
lacks Nothing (Just _) = True
lacks (Just wanted) (Just allowed) = not (all (permits allowed) wanted)

-- Whether a CA limited to these names may sign for the name: for a listed
-- domain and the names below it, as a name limit reads, for only the names
-- below the domain of one that leads with "*.", and for a listed address.
permits :: [Text] -> Text -> Bool
permits allowed name = any covers allowed
  where
    plain = T.dropWhileEnd (== '.') . T.toLower
    wanted = plain name
    covers entry = case T.stripPrefix "*." entry of
      Just domain -> ("." <> plain domain) `T.isSuffixOf` wanted
      Nothing -> wanted == plain entry || ("." <> plain entry) `T.isSuffixOf` wanted

-- The limit of the CA that replaces one: the wanted names and those of the
-- replaced CA's limit, so that instances that want other names, as during a
-- deployment, do not replace each other's CA in turn.
widened :: Maybe [Text] -> Maybe [Text] -> Maybe [Text]
widened Nothing _ = Nothing
widened (Just wanted) allowed = Just (nub (wanted ++ maybe [] id allowed))

-- With an adopted value: its newest CA that the instance holds.
issueHeld :: Run -> [Held] -> Maybe CaValue -> IO ()
issueHeld run holding adoptedValue = case adoptedValue of
  Just value
    | (position, h) : _ <- [(p, h) | (p, ca) <- zip [0 ..] (cas value), Just h <- [find ((== fingerprint ca) . fingerprint . heldCa) holding]] ->
        issue run (limits value) (heldCa h, heldKey h) (chainOf value position)
  _ -> own run holding 0 >>= \(ca, allowed) -> issue run [allowed] ca []

-- The cross-certificates that follow a certificate of the CA at a position.
chainOf :: CaValue -> Integer -> [Certificate]
chainOf value position = map (crossAt value) (Kernel.chain (lineage value) position)

propose :: Run -> Maybe Revision -> Value -> IO ()
propose run replaces value =
  handOff (stage run) 0o644 (proposal (settings run)) (BL.toStrict (encode (Proposal replaces value)))

-- Keeps each certificate while the CA issued it for the same names less than
-- half a day ago, so that each daily run issues the others again whenever it
-- starts within its hour. The combined file has the certificate,
-- the chain after it and its key; of the two files, one has the certificate
-- and the chain, the other the key.
--
-- A certificate has only the names that every listed CA may sign for: an
-- application that still relies on an older CA accepts no certificate with
-- another name, whoever signed it. The other names follow once every
-- application relies on the current CA and the older ones are no longer
-- listed. A certificate with none of its names left has them all.
issue :: Run -> [Maybe [Text]] -> (Certificate, Text) -> [Certificate] -> IO ()
issue run permitted ca chain' = do
  let configured = settings run
      own' = statePath run
      leafPath entry = leavesDirectory own' </> T.unpack (label entry) ++ ".json"
      allowedBy name = maybe True (`permits` name)
      namesOf entry = case [name | name <- names entry, all (allowedBy name) permitted] of
        [] -> names entry
        kept -> kept
  readers <- traverse (fmap groupID . getGroupEntryForName . T.unpack) (group configured)
  changed <- newIORef False
  withSigning (own' </> "work") ca $ \signing ->
    forM_ (issued configured) $ \entry -> do
      kept <- readLeaf (leafPath entry)
      usable <- case kept of
        Just l
          | leafNames l == namesOf entry && leafIdentity l == identity entry && leafDays l == days entry ->
              and <$> sequence [validFor (days entry * 86400 - 43200) (leafCertificate l), issuedBy signing (leafCertificate l), belongs (leafCertificate l) (leafKey l)]
        _ -> pure False
      current' <- case kept of
        Just l | usable -> pure l
        _ -> do
          (c, key') <-
            if intermediate entry
              then newIntermediate signing (unit configured) (days entry)
              else newLeaf signing (namesOf entry) (spiffeIdText <$> identity entry) (days entry)
          let l = Leaf c key' (namesOf entry) (identity entry) (days entry)
          keepLeaf (leafPath entry) l
          pure l
      let joined parts = T.encodeUtf8 (T.concat [T.strip part <> "\n" | part <- parts])
          chained = pem (leafCertificate current') : map pem chain'
          put mode path contents = do
            before <- readOptionalFile path
            -- Only what differs is replaced: a new file is root's alone until its
            -- group is set, which a reader must not meet at each run.
            when (before /= Just contents) $ do
              writeIORef changed True
              privateFile path >>= \f -> write Atomic (Just mode) f contents
            for_ readers (setOwnerAndGroup path 0)
      for_ (combined entry) $ \path -> put (maybe 0o600 (const 0o640) readers) path (joined (chained ++ [leafKey current']))
      for_ (certificate entry) $ \path -> put 0o644 path (joined chained)
      for_ (key entry) $ \path -> put (maybe 0o600 (const 0o640) readers) path (joined [leafKey current'])
  privateFile (own' </> "issuing") >>= \f -> write Atomic (Just 0o600) f (T.encodeUtf8 (fingerprintText (fingerprint (fst ca)) <> "\n"))
  let wanted = concatMap files (issued configured)
  present' <- listIfPresent (issuedDirectory configured)
  forM_ present' $ \name -> unless ((issuedDirectory configured </> name) `elem` wanted) (removeIfExists (issuedDirectory configured </> name))
  leaves <- listIfPresent (leavesDirectory own')
  forM_ leaves $ \name -> unless ((leavesDirectory own' </> name) `elem` map leafPath (issued configured)) (removeIfExists (leavesDirectory own' </> name))
  -- The workload reads its certificates again. A failure is the workload's
  -- to show: the certificates are issued, and the next change tries again.
  different <- readIORef changed
  for_ (renewed configured) $ \command -> when different $ case command of
    program : arguments -> do
      result <- trySync (filterBytes program arguments "")
      case result of
        Right (ExitSuccess, _, _) -> pure ()
        Right (_, _, errors) -> logLine ("Could not announce the new certificates: " ++ BC.unpack (BC.strip errors))
        Left err -> logLine ("Could not announce the new certificates: " ++ describe err)
    [] -> pure ()

-- After a start or reload: tells the mesh which CA this instance now issues
-- with, for its peers.
report :: FilePath -> IO ()
report directory = do
  configured <- readJson (directory </> "certificates.json")
  issuing <- readOptionalFile (state configured </> "issuing")
  for_ issuing $ \raw -> case parseFingerprint (T.strip (T.decodeUtf8 raw)) of
    Left reason -> logLine ("Could not report the CA in use: " ++ reason)
    -- netd may be restarting, as during a deployment: without a report, the
    -- mesh could count this instance neither among the holdouts nor the
    -- unlisted. The retries end within a minute, well inside the service's
    -- start and reload timeouts.
    Right fp -> do
      deadline <- (+ 60) <$> getMonotonicTime
      let attempt = do
            -- No attempt runs past the deadline.
            remaining <- (deadline -) <$> getMonotonicTime
            -- Starting the mesh's command can fail too, as while it is replaced.
            result <- timeout (max 1 (min 10000000 (floor (remaining * 1000000)))) (trySync (filterBytes (mesh configured) ["ctl", "report", T.unpack (unit configured), "ca", T.unpack (fingerprintText fp)] ""))
            left <- (deadline -) <$> getMonotonicTime
            case result of
              Just (Right (ExitSuccess, _, _)) -> pure ()
              _ | left > 2 -> threadDelay 2000000 >> attempt
              Just (Right (_, _, errors)) -> logLine ("Could not report the CA in use: " ++ BC.unpack (BC.strip errors))
              Just (Left err) -> logLine ("Could not report the CA in use: " ++ describe err)
              Nothing -> logLine "Could not report the CA in use: the mesh did not answer"
      attempt
