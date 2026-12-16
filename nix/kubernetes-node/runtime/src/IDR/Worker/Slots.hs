{-# LANGUAGE OverloadedStrings #-}

-- Pod slots that kubelet sees: the subordinate ranges it reads at start,
-- the slots its recorded Pod mappings use, and the exposure decision.
module IDR.Worker.Slots
  ( usedSlots,
    exposure,
    writeSubordinate,
    subordinateFiles,
    subordinateBinds,
    requireSubordinate,
  )
where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson
import Data.ByteString.Char8 qualified as B
import Data.Maybe (catMaybes)
import IDR.Common.File (optionalFile)
import IDR.Worker.Ranges (slotSize)
import IDR.Worker.Runtime (readUntrusted)
import IDR.Worker.Settings
import MAlonzo.Code.ForeignPolicy qualified as Policy
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (..), hSetFileSize, withBinaryFile)
import System.Posix.Files (getSymbolicLinkStatus, isRegularFile, setFileMode)

newtype Mappings = Mappings [(Integer, Integer, Integer)]

instance FromJSON Mappings where
  parseJSON = withObject "userns" $ \o -> do
    uids <- o .: "uidMappings" >>= mapM entry
    gids <- o .: "gidMappings" >>= mapM entry
    unless (uids == gids) (fail "different UID and GID mappings")
    pure (Mappings uids)
    where
      entry = withObject "mapping" $ \m -> (,,) <$> m .: "containerId" <*> m .: "hostId" <*> m .: "length"

-- One past the highest slot that a recorded Pod mapping uses. A mapping
-- that cannot be read makes the exposure unknown, which stops the start.
usedSlots :: Settings -> Ids -> IO Integer
usedSlots s ids = do
  let pods = kubeletRoot s </> "pods"
  present <- doesDirectoryExist pods
  if not present
    then pure 0
    else do
      uids <- listDirectory pods
      found <- forM uids $ \uid -> do
        bytes <- readUntrusted (pods </> uid </> "userns")
        case bytes of
          Nothing -> pure Nothing
          Just raw -> case eitherDecodeStrict' raw of
            Left e -> fail ("cannot read the user namespace of Pod " ++ uid ++ ": " ++ e)
            Right (Mappings ms) -> do
              indices <- forM ms $ \(container, hostId, len) -> do
                let index = (hostId - kubeletFirst ids) `div` slotSize
                when (container /= 0 || len /= slotSize || hostId < kubeletFirst ids || (hostId - kubeletFirst ids) `mod` slotSize /= 0) $
                  fail ("unexpected user namespace of Pod " ++ uid)
                pure index
              pure (Just (maximum (0 : map (+ 1) indices)))
      pure (maximum (0 : catMaybes found))

-- Slots to expose to kubelet for an effective maxPods.
exposure :: Settings -> Ids -> Integer -> IO Integer
exposure s ids pods = do
  when (pods > configured ids) $
    fail ("maxPods " ++ show pods ++ " exceeds podSlots " ++ show (configured ids) ++ " of worker " ++ show (unit s))
  used <- usedSlots s ids
  case Policy.expose pods used (reservedSlots ids) of
    Just n -> pure n
    Nothing
      | pods > reservedSlots ids -> fail ("maxPods " ++ show pods ++ " needs more than the " ++ show (reservedSlots ids) ++ " slots of the running namespaces. A larger reservation applies when the drained worker starts again")
      | otherwise -> fail ("recorded Pod mappings use " ++ show used ++ " slots, more than the " ++ show (reservedSlots ids) ++ " reserved")

subordinateFiles :: Settings -> [FilePath]
subordinateFiles s = [runtimeDir s </> "subuid", runtimeDir s </> "subgid", runtimeDir s </> "passwd"]

-- Where the worker sees them.
subordinateBinds :: Settings -> [(FilePath, FilePath)]
subordinateBinds s = zip (subordinateFiles s) ["/etc/subuid", "/etc/subgid", "/etc/passwd"]

-- Without the files kubelet would take the whole ID space for its Pods,
-- and getsubids reads no file behind a link.
requireSubordinate :: Settings -> IO ()
requireSubordinate s = forM_ (map snd (subordinateBinds s)) $ \path -> do
  status <- optionalFile (getSymbolicLinkStatus path)
  unless (maybe False isRegularFile status) $
    fail (path ++ " must be a regular file: kubelet reads its account and Pod ID ranges from the one that the worker binds there")

-- Kubelet looks up the account kubelet and then reads /etc/subuid and
-- /etc/subgid through getsubids. The worker binds these files there, so
-- rewrite them in place. The host itself has no such account: any other
-- kubelet on the machine would then refuse to start without ranges.
writeSubordinate :: Settings -> Ids -> Integer -> IO ()
writeSubordinate s ids exposed = do
  let line = B.pack ("kubelet:" ++ show (kubeletFirst ids) ++ ":" ++ show (exposed * slotSize) ++ "\n")
      named = any (B.isPrefixOf "kubelet:") . B.lines
      account = "kubelet:x:65534:65534:Name of the Pod ID ranges:/var/empty:/run/current-system/sw/bin/nologin\n"
  -- A host mode kubelet already has the earlier file in place of /etc/passwd.
  host <- B.readFile "/proc/1/root/etc/passwd"
  let accounts = if named host then host else B.unlines (B.lines host) <> account
  forM_ (zip (subordinateFiles s) [line, line, accounts]) (uncurry rewrite)
  where
    rewrite path content = do
      current <- B.readFile path
      when (current /= content) $
        withBinaryFile path ReadWriteMode $ \h ->
          hSetFileSize h 0 >> B.hPut h content
      setFileMode path 0o644
