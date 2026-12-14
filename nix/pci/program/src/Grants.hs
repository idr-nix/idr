module Grants (install, changedMounts, revoke, permissions, dropins) where

import Control.Monad (forM, forM_, unless, when)
import Data.ByteString.Char8 qualified as B
import Data.List (isSuffixOf, nub, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes)
import IDR.Common.File (optionalFile, removeIfExists)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.Posix.Files
import System.Process (callProcess)
import Types

entries :: Receipt -> [(Device, Access, Integer)]
entries receipt = [(d, n, g) | (key, ns) <- M.toList receipt.access, Just d <- [M.lookup key receipt.plan], n <- ns, Just g <- [n.grant]]

-- A native node may be common to several logical devices.
permissions :: Receipt -> IO ()
permissions receipt = forM_ (entries receipt) $ \(d, n, g) -> do
  status <- getFileStatus n.resolved
  unless (sameNode n status) $ fail (n.path ++ " changed while preparing permissions")
  if passthrough d
    then do
      let gid = fromIntegral g
      when (fileGroup status /= gid || fileOwner status /= 0) $ setOwnerAndGroup n.resolved 0 gid
      setFileMode n.resolved 0o660
    else
      unless (null d.consumers) $
        callProcess "setfacl" ["-m", "g:" ++ show g ++ ":" ++ n.mode, n.resolved]

sameNode :: Access -> FileStatus -> Bool
sameNode n status = n.number == fromIntegral (specialDeviceID status) && n.inode == fromIntegral (fileID status)

revoke :: Receipt -> Receipt -> IO ()
revoke old next = forM_ (entries old) $ \(d, n, g) -> do
  let keep = any (\(d', n', g') -> n == n' && g == g' && not (null d'.consumers)) (entries next)
  unless (keep || null d.consumers) $ do
    current <- optionalFile (getFileStatus n.resolved)
    forM_ current $ \status ->
      when (sameNode n status) $
        if passthrough d
          then do
            setFileMode n.resolved 0o600
            setOwnerAndGroup n.resolved 0 0
          else callProcess "setfacl" ["-x", "g:" ++ show g, n.resolved]

-- Paths may contain a colon, the separator between source and destination.
bindPath :: String -> String
bindPath = concatMap (\c -> if c == ':' then "\\x3a" else [c])

rules :: Consumer -> [Access] -> [(String, [String])]
rules c nodes =
  [(c.target, allow), (c.unit ++ ".service", groups ++ mounts ++ child)]
  where
    allow = ["DeviceAllow=" ++ n.resolved ++ " " ++ n.mode | n <- nodes]
    -- An allow list on an otherwise unrestricted child would also deny
    -- unrelated devices which the parent slice permits.
    child = if c.filtered || c.private then allow else []
    groups = map (("SupplementaryGroups=" ++) . show) (catMaybes (map (.grant) nodes))
    mounts = ["BindPaths=" ++ bindPath n.path | c.private, n <- nodes]

dropins :: Receipt -> Map String [String]
dropins receipt =
  M.map (sort . nub) $
    M.filter (not . null) $
      M.fromListWith
        (++)
        [ pair
        | (key, d) <- M.toList receipt.plan,
          c <- d.consumers,
          let nodes = M.findWithDefault [] key receipt.access,
          pair <- rules c nodes
        ]

changedMounts :: Receipt -> Receipt -> String -> Bool
changedMounts old next unit = bindings old /= bindings next
  where
    bindings r =
      sort
        [ (n.grant, if c.private then Just n else Nothing)
        | (d, ns) <- assigned r unit,
          c <- d.consumers,
          c.unit == unit,
          n <- ns,
          c.private || n.grant /= Nothing
        ]

install :: Map String [String] -> Receipt -> IO Bool
install previous receipt = do
  let desired = dropins receipt
      file unit = "/run/systemd/system" </> (unit ++ ".d") </> "zz-idr-pci.conf"
  removed <- forM (M.keys (M.difference previous desired)) $ \unit -> do
    present <- doesFileExist (file unit)
    removeIfExists (file unit)
    pure present
  written <- forM (M.toList desired) $ \(unit, settings) ->
    let header = if ".slice" `isSuffixOf` unit then "[Slice]" else "[Service]"
     in writeChanged (file unit) (B.pack (unlines (header : settings)))
  pure (or removed || or written)
