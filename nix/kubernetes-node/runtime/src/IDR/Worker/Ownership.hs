-- Directories that belong to the worker's root. With a user namespace,
-- that is a host ID of the reservation; without one, host root. A change
-- of isolation shifts the IDs of a whole tree once, or empties a reset
-- tree, after the drain that the change requires.
module IDR.Worker.Ownership (prepareOwned) where

import Control.Exception (bracket)
import Control.Monad (forM_, unless, when)
import IDR.Worker.Linux (emptyBelow, openOwned, shiftBelow)
import IDR.Worker.Settings (Owned (..))
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Posix.Files
import System.Posix.IO (closeFd)

-- worker: the worker root's host ID. previous: the other root that may own
-- a tree from before, whose range of 65,536 IDs moves to worker's. An
-- interrupted move starts again: the top directory changes last.
prepareOwned :: Integer -> Integer -> [Owned] -> IO ()
prepareOwned worker previous entries = do
  forM_ (filter reset entries) $ \o -> do
    let path = ownedPath o
        owner = ownerOf o
    bracket (openOwned path) closeFd $ \directory -> do
      owners <- entryOwners path
      when (previous /= owner && previous `elem` owners && owner `notElem` owners) $ do
        hPutStrLn stderr ("Emptying " ++ path ++ ", which the worker used with its other isolation")
        emptyBelow directory path
  forM_ entries $ \o -> do
    let path = ownedPath o
        owner = ownerOf o
    bracket (openOwned path) closeFd $ \directory -> do
      st <- getFdStatus directory
      let uid = fromIntegral (fileOwner st)
      when (recursive o && uid /= worker) $ do
        unless (uid == previous) $
          fail (path ++ " belongs to ID " ++ show uid ++ ", neither this worker's " ++ show worker ++ " nor " ++ show previous ++ "; move its data away or restore its reservation")
        shiftBelow directory path previous worker
      when (uid /= owner || fromIntegral (fileGroup st) /= owner) $
        setFdOwnerAndGroup directory (fromIntegral owner) (fromIntegral owner)
      setFdMode directory (fromIntegral (ownedMode o))
  where
    ownerOf o = if hostRoot o then 0 else worker

-- The owners of a tree's entries tell which root used it last. Its top can
-- return to host root at boot, as the guard of a data directory does.
-- lost+found belongs to a file system mounted there.
entryOwners :: FilePath -> IO [Integer]
entryOwners path = do
  names <- filter (/= "lost+found") <$> listDirectory path
  mapM (fmap (fromIntegral . fileOwner) . getSymbolicLinkStatus . (path </>)) names
