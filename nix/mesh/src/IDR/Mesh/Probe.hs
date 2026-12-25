-- The peer endpoints that fail their health check, as the underlay service
-- reports them.
module IDR.Mesh.Probe (Target (..), saveUnhealthy, savedUnhealthy, unhealthyFile, unhealthyVersion) where

import Control.Monad (void)
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import IDR.Mesh.Common (atomicWrite, describe, encodeState, logLine, readSaved, removeIfExists, trySync)
import IDR.Underlay.Probe (Target (..))

-- The unhealthy addresses survive an agent restart, so the first desired state
-- after it keeps the endpoints netd uses.
unhealthyFile :: FilePath
unhealthyFile = "/run/idr-mesh-agent/unhealthy.json"

-- See `encodeState`.
unhealthyVersion :: Int
unhealthyVersion = 1

savedUnhealthy :: IO (Set Target)
savedUnhealthy = fromMaybe Set.empty <$> readSaved unhealthyVersion unhealthyFile

-- The file only carries the state over a restart. One that could not be
-- updated is removed, so a restart never trusts a stale set.
saveUnhealthy :: Set Target -> IO ()
saveUnhealthy failing =
  trySync (atomicWrite unhealthyFile (encodeState unhealthyVersion failing)) >>= either forget pure
  where
    forget err = do
      logLine ("Could not save unhealthy addresses: " ++ describe err)
      void (trySync (removeIfExists unhealthyFile))
