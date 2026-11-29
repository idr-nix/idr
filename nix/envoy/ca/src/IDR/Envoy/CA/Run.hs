{-# LANGUAGE OverloadedStrings #-}

-- As root, at each start and reload of an Envoy with idr.envoy.caSecret:
-- gathers what the instance knows of the shared CA, lets the kernel decide,
-- proposes what it decided, and issues each domain's certificate.
module IDR.Envoy.CA.Run (certificates, report) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (Value, eitherDecodeStrict', encode)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.List (find, sortOn)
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
import IDR.Envoy.CA.OpenSSL
import IDR.Envoy.CA.Settings
import IDR.Envoy.CA.State
import IDR.Envoy.CA.Types qualified as K
import IDR.Envoy.CA.Value
import MAlonzo.Code.IDR.Envoy.CA.Foreign qualified as Kernel
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory, takeFileName, (</>))
import System.Posix.Files (setFileMode)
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
    then begin configured >>= reconcile True
    else logLine "The mesh has not prepared this service's mesh and ID yet; the certificates stay as they are"

-- Only root enters the state. That of another mesh or service ID, whose
-- instances elsewhere may still use its CA, is not this service's.
begin :: Settings -> IO Run
begin configured = do
  let home = state configured
      unitState = takeDirectory home
  forM_ [takeDirectory unitState, unitState, home, casDirectory home, leavesDirectory home] (directory 0o700)
  forM_ [takeDirectory (issuedDirectory configured), issuedDirectory configured] (directory 0o700)
  others <- filter (/= takeFileName home) <$> listIfPresent unitState
  forM_ others (removePathForcibly . (unitState </>))
  privateState <- private home
  -- The passphrase as of this run, which a deployment may replace meanwhile:
  -- its first line, all that OpenSSL reads of it.
  phrase <- BC.takeWhile (/= '\n') <$> readRegularFile (secret configured)
  -- OpenSSL reads at most 1023 bytes, up to a NUL: a longer or NUL-cut line
  -- would open what a shorter one does.
  when (BC.null phrase || BC.length phrase > 1023 || BC.elem '\0' phrase) $
    fail "caSecret's first line must hold the passphrase: 1 to 1023 bytes, without NUL"
  let copy = home </> "passphrase"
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

reconcile :: Bool -> Run -> IO ()
reconcile again run = do
  holding <- readHolding (statePath run)
  adoptedRaw <- readAdopted (statePath run)
  -- Without a CA yet, as on a first start, the instance waits for the shared
  -- CA, if there is one, rather than make another.
  when (null holding) $ readOptionalFile (current (settings run)) >>= \raw -> when (raw == Nothing) (settle (settings run) Nothing)
  (observed, raw) <- observe (settings run)
  let adoptedValue = adoptedRaw >>= parseValue
  opened <- case observed of
    Valid _ value -> openCurrent run value
    _ -> pure Nothing
  facts <- case observed of
    Absent -> pure (K.Facts K.Missing (generation <$> adoptedValue) False [] False False)
    Damaged _ -> pure (K.Facts K.Corrupt (generation <$> adoptedValue) False [] False False)
    Valid _ value -> gather run holding adoptedValue value opened
  case Kernel.decide facts of
    K.ProposeAdopted -> case (adoptedRaw, adoptedValue) of
      (Just original, Just value) -> do
        propose run (revisionOf observed) original
        issueHeld run holding (Just value)
      _ -> first' holding raw (revisionOf observed)
    K.Bootstrap -> first' holding raw Nothing
    K.Repair -> first' holding raw (revisionOf observed)
    K.Maintain remove rekey | Valid revision' value <- observed -> do
      ca <- currentCa run holding value opened
      settleOn run holding value ca opened
      when (remove || rekey) $ do
        sealed <- if rekey then rekeyed value <$> seal (secret' run) (snd ca) else pure value
        propose run (Just revision') (renderValue (if remove then pruned sealed else sealed))
      issue run ca (chainOf value 0)
    K.Rotate signer | Valid revision' value <- observed -> do
      issuer <-
        if signer == 0
          then do
            ca <- currentCa run holding value opened
            settleOn run holding value ca opened
            pure ca
          else heldAt holding value signer
      (next, key) <- newCa (unit (settings run))
      crossed <- withSigning (statePath run </> "work") issuer (`crossSign` next)
      sealed <- seal (secret' run) key
      hold (statePath run) (Held next key (under run) (generation value + 1))
      propose run (Just revision') (renderValue (rotated value next sealed crossed signer))
      -- Until the value changes.
      issue run issuer (chainOf value signer)
    K.Wait issuer | Valid _ value <- observed -> do
      logLine "caSecret opens no key of the current CA; issuing with an older CA that applications still trust, until this instance gets the newer passphrase"
      ca <- heldAt holding value issuer
      issue run ca (chainOf value issuer)
    K.Unlisted -> do
      logLine "caSecret opens no key of the shared CA, and the instance holds none of its CAs; issuing with a CA of its own, which applications do not trust"
      ca <- own run holding 0
      issue run ca []
    -- The kernel decides these only for a valid value.
    _ -> fail "The CA kernel decided on a value it was not given"
  where
    -- Settles from the value that the kernel decided on.
    first' holding before replaces = do
      -- A CA's key is sealed only under the passphrase that created it.
      ca <- own run (filter ((== under run) . heldUnder) holding) 1
      sealed <- seal (secret' run) (snd ca)
      propose run replaces (renderValue (first (fst ca) sealed))
      -- When instances propose at once, one CA is stored, which all of them
      -- then issue with.
      if again
        then settle (settings run) before >> reconcile False run
        else issue run ca []

-- The kernel's facts about a valid value.
gather :: Run -> [Held] -> Maybe CaValue -> CaValue -> Maybe Text -> IO K.Facts
gather run holding adoptedValue value opened = do
  let holdings = map (holdingOf run holding) (cas value)
  let openable = isJust opened || listToMaybe holdings `notElem` [Nothing, Just K.NotHeld]
  expiring <- if openable then not <$> validFor 31536000 (top value) else pure False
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
  hold (statePath run) (Held ca key passphrase' (generation value))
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

-- A CA of the instance's own: the newest it holds, or a new one.
own :: Run -> [Held] -> Integer -> IO (Certificate, Text)
own run holding for = case sortOn (Down . heldFor) holding of
  h : _ -> pure (heldCa h, heldKey h)
  [] -> do
    (ca, key) <- newCa (unit (settings run))
    hold (statePath run) (Held ca key (under run) for)
    pure (ca, key)

-- With an adopted value: its newest CA that the instance holds.
issueHeld :: Run -> [Held] -> Maybe CaValue -> IO ()
issueHeld run holding adoptedValue = case adoptedValue of
  Just value
    | (position, h) : _ <- [(p, h) | (p, ca) <- zip [0 ..] (cas value), Just h <- [find ((== fingerprint ca) . fingerprint . heldCa) holding]] ->
        issue run (heldCa h, heldKey h) (chainOf value position)
  _ -> own run holding 0 >>= \ca -> issue run ca []

-- The cross-certificates that follow a certificate of the CA at a position.
chainOf :: CaValue -> Integer -> [Certificate]
chainOf value position = map (crossAt value) (Kernel.chain (lineage value) position)

propose :: Run -> Maybe Revision -> Value -> IO ()
propose run replaces value =
  handOff (stage run) 0o644 (proposal (settings run)) (BL.toStrict (encode (Proposal replaces value)))

-- Keeps each domain's certificate while it is valid for three days more and
-- issued by the CA; issues the others again. Envoy's file has the
-- certificate, the chain after it and its key.
issue :: Run -> (Certificate, Text) -> [Certificate] -> IO ()
issue run ca chain' = do
  let configured = settings run
      own' = statePath run
      leafPath entry = leavesDirectory own' </> takeBaseName (file entry) ++ ".json"
  withSigning (own' </> "work") ca $ \signing ->
    forM_ (issued configured) $ \entry -> do
      kept <- readLeaf (leafPath entry)
      usable <- case kept of
        Just l -> and <$> sequence [validFor 259200 (leafCertificate l), issuedBy signing (leafCertificate l), belongs (leafCertificate l) (leafKey l)]
        Nothing -> pure False
      current' <- case kept of
        Just l | usable -> pure l
        _ -> do
          (c, key) <- newLeaf signing (domain entry)
          let l = Leaf c key
          keepLeaf (leafPath entry) l
          pure l
      let contents = T.concat [T.strip part <> "\n" | part <- pem (leafCertificate current') : map pem chain' ++ [leafKey current']]
      privateFile (file entry) >>= \f -> write Atomic (Just 0o600) f (T.encodeUtf8 contents)
  privateFile (own' </> "issuing") >>= \f -> write Atomic (Just 0o600) f (T.encodeUtf8 (fingerprintText (fingerprint (fst ca)) <> "\n"))
  let wanted = map file (issued configured)
  present' <- listIfPresent (issuedDirectory configured)
  forM_ present' $ \name -> unless ((issuedDirectory configured </> name) `elem` wanted) (removeIfExists (issuedDirectory configured </> name))
  leaves <- listIfPresent (leavesDirectory own')
  forM_ leaves $ \name -> unless ((leavesDirectory own' </> name) `elem` map leafPath (issued configured)) (removeIfExists (leavesDirectory own' </> name))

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
            result <- timeout (max 1 (min 10000000 (floor (remaining * 1000000)))) (trySync (filterBytes (mesh configured) ["ctl", "report", T.unpack (unit configured), "envoy-ca", T.unpack (fingerprintText fp)] ""))
            left <- (deadline -) <$> getMonotonicTime
            case result of
              Just (Right (ExitSuccess, _, _)) -> pure ()
              _ | left > 2 -> threadDelay 2000000 >> attempt
              Just (Right (_, _, errors)) -> logLine ("Could not report the CA in use: " ++ BC.unpack (BC.strip errors))
              Just (Left err) -> logLine ("Could not report the CA in use: " ++ describe err)
              Nothing -> logLine "Could not report the CA in use: the mesh did not answer"
      attempt
