{-# LANGUAGE OverloadedStrings #-}

-- ID-mapped views of host directories for each exposed Pod slot. A Pod in
-- a user namespace of its own cannot map a file system that the host
-- mounted, and neither can the worker. The host maps them once per slot;
-- the runtime adapter selects them when it creates a container.
module IDR.Worker.Views
  ( viewsRoot,
    slotDirectory,
    prepare,
    withdraw,
  )
where

import Control.Exception (finally, onException)
import Control.Monad (forM, forM_, when)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import IDR.Worker.Linux
import IDR.Worker.Ranges
import IDR.Worker.Settings
import System.FilePath ((</>))
import System.Posix.IO (closeFd)
import System.Posix.Types (Fd)

viewsRoot :: FilePath
viewsRoot = "/run/idr-worker/views"

slotDirectory :: Integer -> FilePath
slotDirectory index = viewsRoot </> show index

-- Attaches the views of slots [from, to) in the worker mount namespace,
-- 64 slots per entry into the namespace.
prepare :: Settings -> Ids -> Fd -> Integer -> Integer -> IO ()
prepare s ids mntns from to = forM_ (batches [from .. to - 1]) $ \batch -> do
  trees <- concat <$> mapM slot batch
  attachIn mntns (workerRoot ids) trees `finally` mapM_ (closeFd . fst) trees
  where
    batches [] = []
    batches xs = let (a, b) = splitAt 64 xs in a : batches b
    slot index = do
      let local = kubeletFirst ids + index * slotSize
      hostFirst <- maybe (fail ("slot " ++ show index ++ " spans two reservation segments")) pure (slotHost (segments ids) local)
      -- On-disk IDs from the first column appear as the slot's host IDs.
      let line from' = unwords [show from', show hostFirst, show slotSize] ++ "\n"
          onDisk host' = if host' then 0 else workerRoot ids
          kinds = [host' | host' <- [False, True], any ((== host') . hostMapping) (views s)]
      namespaces <- forM kinds $ \host' -> (,) host' <$> newUserNamespace (line (onDisk host')) (line (onDisk host'))
      flip finally (mapM_ (closeFd . snd) namespaces) $
        forM (views s) $ \v -> do
          let userns = fromMaybe (error "view mapping") (lookup (hostMapping v) namespaces)
          tree <- cloneTree (viewSource v)
          idmapTree (viewSource v) tree userns (not (writable v)) `onException` closeFd tree
          pure (tree, slotDirectory index </> T.unpack (viewName v))

-- Removes the views of slots [from, to).
withdraw :: Settings -> Ids -> Fd -> Integer -> Integer -> IO ()
withdraw s ids mntns from to =
  when (to > from) $
    detachIn mntns (workerRoot ids) $
      concat [[slotDirectory index </> T.unpack (viewName v) | v <- views s] ++ [slotDirectory index] | index <- [from .. to - 1]]
