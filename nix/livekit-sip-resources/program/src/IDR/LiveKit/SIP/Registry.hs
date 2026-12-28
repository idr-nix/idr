-- One mesh lease holder plans changes against a sealed declaration. The
-- lease can move while it is waiting for LiveKit or for an etcd proposal.
module IDR.LiveKit.SIP.Registry
  ( Writer,
    Snapshot,
    begin,
    owns,
    readRegistry,
    state,
    publish,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Durable), handOff, private, privateFile, readOptionalFile, write)
import IDR.Common.MeshValue (Proposal (..), Revision, Stored (..), nextRevision, thisVersion, toRevision)
import IDR.Common.Process (tryChild)
import IDR.LiveKit.SIP.Types
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeDirectory, (</>))

data Writer = Local FilePath | Leased Settings Mesh FilePath BS.ByteString

data Snapshot = Snapshot {revision :: Maybe Revision, state :: Registry}

leaseHeld :: Mesh -> IO Bool
leaseHeld mesh = do
  now <- getPOSIXTime
  raw <- readOptionalFile mesh.lease
  let leased = withObject "lease" $ \o -> do
        thisVersion o
        held <- o .: "held"
        end <- o .: "until"
        pure (held && fromIntegral (end :: Integer) > now)
  pure ((raw >>= decodeStrict' >>= parseMaybe leased) == Just True)

begin :: Settings -> IO (Maybe Writer)
begin settings = case settings.mesh of
  Nothing -> pure (Just (Local settings.registry))
  Just mesh -> beginLeased settings mesh

-- Run the declaration checker once per reconciliation. Before each write,
-- require that very same declaration and a current mesh observation.
beginLeased :: Settings -> Mesh -> IO (Maybe Writer)
beginLeased settings mesh = do
  held <- leaseHeld mesh
  if not held
    then pure Nothing
    else case mesh.check of
      exe : args@["check", _, declaration, _] -> do
        before <- readOptionalFile declaration
        (code, _, _) <- tryChild exe args ""
        pure $ case before of
          Just bytes | code == ExitSuccess -> Just (Leased settings mesh declaration bytes)
          _ -> Nothing
      _ -> fail "Invalid mesh declaration check"

owns :: Writer -> Snapshot -> IO ()
-- The standalone unit is the sole writer of its private state directory.
owns (Local _) _ = pure ()
owns (Leased settings mesh declaration checked) snapshot = do
  let fresh = takeDirectory (takeDirectory declaration) </> ".fresh.json"
  current <- readOptionalFile declaration
  ledger <- readRegistry settings
  certainty <- readOptionalFile fresh
  held <- leaseHeld mesh
  unless
    ( current == Just checked
        && snapshot.revision == ledger.revision
        && held
        && (certainty >>= decodeStrict' >>= parseMaybe thisVersion) == Just ()
    )
    $ fail "SIP controller ownership changed"

readRegistry :: Settings -> IO Snapshot
readRegistry settings =
  readOptionalFile settings.registry >>= \case
    Nothing -> pure (Snapshot Nothing (Registry settings.url Map.empty Nothing))
    Just raw -> case decodeStrict' raw of
      Just (Stored rev val) | Success r <- fromJSON val -> do
        unless (r.server == settings.url) (fail "SIP ownership belongs to a different LiveKit URL")
        pure (Snapshot (Just rev) r)
      _ -> fail "Invalid livekit-sip-ids ownership ledger"

-- The proposal must win its compare-and-swap before the next API operation.
-- A unique pending token distinguishes competing creates of the same name.
publish :: Writer -> Snapshot -> Registry -> IO Snapshot
publish (Local path) previous next = do
  rev <- maybe (toRevision 1) nextRevision previous.revision
  file <- privateFile path
  write Durable (Just 0o600) file (BL.toStrict (encode (Stored rev (toJSON next))))
  pure (Snapshot (Just rev) next)
publish writer@(Leased settings mesh _ _) previous next = do
  stage <- private "/var/lib/idr-mesh/drafts"
  -- A create in flight can outlive the lease. Its response is still the
  -- only evidence of ownership. Complete just that pending revision by
  -- CAS, also after a handover. No fresh operation can start on it.
  case previous.state.pending of
    Nothing -> owns writer previous
    Just _ -> unless (next.pending == Nothing) (fail "Unresolved SIP resource creation")
  handOff stage 0o644 mesh.proposal (BL.toStrict (encode (Proposal previous.revision (toJSON next))))
  start <- getMonotonicTime
  let wait = do
        found <- readRegistry settings
        if found.revision /= previous.revision
          then
            if found.state == next
              then pure found
              else fail "SIP ownership ledger changed concurrently"
          else do
            now <- getMonotonicTime
            when (now - start > 15) (fail "Timed out publishing SIP ownership")
            threadDelay 100000
            wait
  wait
