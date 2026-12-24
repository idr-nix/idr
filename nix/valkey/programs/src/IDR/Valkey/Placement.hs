{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}

-- Root proposes placements. Only the value committed by the mesh determines
-- which shard a server announces and whether it may take slots.
module IDR.Valkey.Placement (place, awaitPlacement, resolve, expansion, identity) where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (delete, find, findIndex, groupBy, nub, nubBy, sortOn, transpose, (\\))
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, isJust, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Generics (Generic)
import IDR.Common.File (handOff, private, readOptionalFile)
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (Proposal (..), Revision, Stored (..))
import IDR.Common.State qualified as State
import IDR.Valkey.Declaration
import IDR.Valkey.Discovery (peerFields)
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeFileName, (</>))
import System.Systemd.Daemon (notifyReady)

-- Persistent mesh name and a machine identifier scoped to this service.
type Member = (Text, Text)

data Layout = Layout {width :: Int, groups :: [[Member]], pending :: [Member]}
  deriving (Generic, FromJSON, ToJSON)

sameMachine :: Member -> Member -> Bool
sameMachine a b = snd a == snd b

-- Take one member per machine before taking a second and then a third.
-- Sort them back together so that at most three consecutive members
-- of the same machine go to different columns.
-- Each later batch is one shard, with one member per machine.
batch :: Layout -> Maybe [[Member]]
batch l
  | null l.groups = do
      let machines = groupBy sameMachine (sortOn snd l.pending)
          available = concat (take 3 (transpose machines))
          selected = sortOn snd (take (3 * l.width) available)
          rows [] = []
          rows xs = take 3 xs : rows (drop 3 xs)
          columns = transpose (rows selected)
      if length selected /= 3 * l.width
        then Nothing
        else do
          preferred <- find (\ms -> length (nub (map snd ms)) == 3) (sequence columns)
          pure (zipWith (\m ms -> m : delete m ms) preferred columns)
  | otherwise =
      let shard = take l.width (nubBy sameMachine l.pending)
       in if length shard == l.width then Just [shard] else Nothing

identity :: FilePath -> IO Text
identity path =
  State.readHeld 1 parseJSON path >>= \case
    State.Held name -> pure name
    _ -> fail "Missing mesh instance name"

layout :: Automatic -> BS.ByteString -> IO (Stored, Layout, Maybe Int)
layout automatic bytes = do
  saved <- either fail pure (eitherDecodeStrict' bytes)
  let parseLayout = withObject "Valkey placement" $ \o -> do
        version <- o .: "version"
        unless (version == (1 :: Int)) $ fail "Unknown Valkey placement version"
        (,) <$> o .: "layout" <*> o .:? "rebalance"
  (l, first) <- either fail pure (parseEither parseLayout saved.value)
  unless (l.width == automatic.width) $ fail "Valkey replicasPerShard differs from the existing cluster"
  let names = map fst (concat l.groups ++ l.pending)
      valid group = length group == l.width && length (nub (map snd group)) == l.width
  unless ((null l.groups || length l.groups >= 3) && all valid l.groups && length (nub names) == length names) $
    fail "Invalid Valkey shard membership"
  unless (all (\i -> i > 3 && i <= length l.groups) first) $ fail "Invalid Valkey expansion"
  pure (saved, l, first)

expansion :: Automatic -> IO (Maybe (Revision, Int, [[Text]]))
expansion automatic = do
  (saved, l, pending) <- BS.readFile automatic.file >>= layout automatic
  pure ((\first -> (saved.revision, first, map (map fst) l.groups)) <$> pending)

memberAt :: Declaration -> FilePath -> IO Member
memberAt d host = do
  name <- identity (host </> "instance.json")
  machine <- BS.readFile "/etc/machine-id"
  pure (name, T.pack (show (hashWith SHA256 (TE.encodeUtf8 (T.pack d.peers) <> machine))))

hasNode :: Declaration -> IO Bool
hasNode d = doesFileExist (d.paths.state </> "nodes.conf")

-- Whether the committed layout, if any, places this member on this machine.
assigned :: Member -> Bool -> Maybe Layout -> IO Bool
assigned member@(name, _) existing committed =
  case committed >>= find (any ((== name) . fst)) . (.groups) of
    Just group
      | member `elem` group -> pure True
      | any (sameMachine member) group -> fail "Another member of this Valkey shard runs on this machine"
    Nothing
      | existing && isJust committed -> fail "No placement for this Valkey node. Restore its mesh name with its data."
    _ -> pure False

-- Runs as the server's user, which only reads the committed layout.
awaitPlacement :: Declaration -> IO ()
awaitPlacement d = forM_ d.automatic $ \automatic -> do
  member <- memberAt d "/run/idr-mesh/host"
  existing <- hasNode d
  let loop :: Int -> IO ()
      loop n = do
        committed <- readOptionalFile automatic.file >>= traverse (layout automatic)
        done <- assigned member existing ((\(_, l, _) -> l) <$> committed)
        unless done $ do
          when (n == 0) (void notifyReady)
          when (n `mod` 30 == 0) (logLine "Waiting for a Valkey shard assignment")
          threadDelay 1000000
          loop (n + 1)
  loop 0

-- Pending names never occupy a place until their shard forms. A member
-- that went away while waiting can still take part when it comes back.
place :: FilePath -> Declaration -> IO ()
place directory d = do
  automatic <- maybe (fail "No automatic placement") pure d.automatic
  member@(name, _) <- memberAt d (directory </> "host")
  let file = takeFileName automatic.file
      stored = directory </> "values" </> takeBaseName d.peers </> file
  stage <- private "/var/lib/idr-mesh/drafts"
  existing <- hasNode d
  let loop = do
        (revision, l, pendingExpansion) <-
          readOptionalFile stored >>= \case
            Nothing -> pure (Nothing, Layout automatic.width [] [], Nothing)
            Just bytes -> do
              (saved, current, pending) <- layout automatic bytes
              pure (Just saved.revision, current, pending)
        let propose next = do
              let added = not (null l.groups) && length next.groups > length l.groups
                  first = if added && automatic.rebalance == Just True then Just (length l.groups + 1) else Nothing
                  value = object (["version" .= (1 :: Int), "layout" .= next] ++ ["rebalance" .= i | Just i <- [pendingExpansion <|> first]])
              handOff stage 0o644 (directory </> "proposals" </> file) (BL.toStrict (encode (Proposal revision value)))
            replace m = if fst m == name then member else m
        done <- assigned member existing (l <$ revision)
        unless done $ do
          if any ((== name) . fst) (concat l.groups)
            then propose l {groups = map (map replace) l.groups}
            else unless existing $ do
              peers <- catMaybes <$> peerFields (directory </> "peers" </> takeFileName d.peers) (.:? "name")
              let pending = if any ((== name) . fst) l.pending then map replace l.pending else l.pending ++ [member]
                  present = filter (\m -> fst m == name || fst m `elem` peers) pending
              case batch l {pending = present} of
                Nothing -> when (pending /= l.pending) $ propose l {pending}
                Just added -> propose (Layout l.width (l.groups ++ added) (pending \\ concat added))
          threadDelay 1000000
          loop
  let registered = doesFileExist ("/run/idr-mesh-agent/registered" </> T.unpack d.unit) >>= \ok -> unless ok (threadDelay 1000000 >> registered)
  registered
  loop

resolve :: Declaration -> IO Declaration
resolve d = case d.automatic of
  Nothing -> pure d
  Just automatic -> do
    name <- identity "/run/idr-mesh/host/instance.json"
    (_, l, _) <- BS.readFile automatic.file >>= layout automatic
    let shard i = "auto-" <> T.pack (show (i + 1 :: Integer))
    (i, group) <-
      maybe (fail "Missing Valkey shard assignment") pure $
        find (any ((== name) . fst) . snd) (zip [0 ..] l.groups)
    let initial = i < 3
        required = if initial then [0 .. 2] else [i]
        share = if initial then Just (i * 16384 `div` 3, (i + 1) * 16384 `div` 3 - 1) else Nothing
        preferred = fmap fst (listToMaybe group) == Just name
        -- Replicas start as empty primaries. Give them distinct epochs
        -- below the primary they will follow.
        epoch = (+ 1) <$> findIndex ((== name) . fst) (concatMap reverse l.groups)
    pure d {cluster = Just (Cluster (shard i) (M.fromList [(shard n, l.width) | n <- required]) preferred automatic.busPort share epoch)}
