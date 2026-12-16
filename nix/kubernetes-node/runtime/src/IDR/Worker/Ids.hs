{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Durable host ID reservations of the Kubernetes workers on one machine.
-- A reservation only grows until an operator retires the worker.
module IDR.Worker.Ids
  ( Machine (..),
    Declared (..),
    Reservation (..),
    Inventory (..),
    readMachine,
    reserve,
    refresh,
    checkDeclared,
    status,
    retire,
    occupants,
    required,
  )
where

import Control.Exception (SomeException, try)
import Control.Monad (filterM, foldM, forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.Encode.Pretty qualified as Pretty
import Data.Aeson.Types (parseEither)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Containers.ListUtils (nubOrd)
import Data.List (intercalate, isPrefixOf, mapAccumL, sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Foreign.C.Error (Errno (..), eNOENT, eSRCH)
import GHC.IO.Exception (IOException (ioe_errno))
import IDR.Common.File (Durability (..), optionalFile, privateFile, readRegularFile, removeIfExists, write)
import IDR.Common.State (Held (..), encodeState, readHeld)
import IDR.Worker.Ranges
import IDR.Worker.Runtime (alive, initPid, live, readDescriptionOf, runtimeFile, unpinAll)
import MAlonzo.Code.ForeignPolicy qualified as Policy
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.Exit (ExitCode (..), exitFailure)
import System.FileLock (SharedExclusive (..), withFileLock)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError)
import System.Posix.Files
import System.Process (readProcessWithExitCode)
import Text.Read (readMaybe)

-- What the active configuration declares, from /etc.
data Machine = Machine
  { pool :: [Range],
    excluded :: [Range],
    workers :: Map Text Declared,
    disabled :: [Text],
    defaultSlots :: Integer,
    stateDirectory :: FilePath,
    metricsFile :: FilePath
  }

instance FromJSON Machine where
  parseJSON = withObject "machine" $ \o ->
    Machine
      <$> o .: "pool"
      <*> o .: "excluded"
      <*> o .: "workers"
      <*> o .:? "disabled" .!= []
      <*> o .: "defaultSlots"
      <*> o .: "stateDirectory"
      <*> o .: "metricsFile"

data Declared = Declared {slots :: Integer, contiguous :: Bool}

instance FromJSON Declared where
  parseJSON = withObject "worker" $ \o -> do
    n <- o .: "slots"
    isolation <- o .: "isolation"
    unless (n > 0) (fail "slots must be positive")
    case isolation :: Text of
      "userNamespace" -> pure (Declared n False)
      "host" -> pure (Declared n True)
      _ -> fail "unknown isolation"

-- Paths and units to check before a retirement. Kept across generations,
-- since a worker absent from the configuration has no other record.
data Inventory = Inventory {units :: [Text], paths :: [FilePath]} deriving (Eq)

instance FromJSON Inventory where
  parseJSON = withObject "inventory" $ \o -> Inventory <$> o .: "units" <*> o .: "paths"

instance ToJSON Inventory where
  toJSON i = object ["units" .= units i, "paths" .= paths i]

data Reservation = Reservation
  { segments :: [Range],
    created :: UTCTime,
    unusedSince :: Maybe UTCTime,
    inventory :: Inventory
  }
  deriving (Eq)

instance FromJSON Reservation where
  parseJSON = withObject "reservation" $ \o ->
    Reservation <$> o .: "segments" <*> o .: "created" <*> o .:? "unusedSince" <*> o .: "inventory"

instance ToJSON Reservation where
  toJSON r =
    object
      [ "segments" .= segments r,
        "created" .= created r,
        "unusedSince" .= unusedSince r,
        "inventory" .= inventory r
      ]

type Book = Map Text Reservation

version :: Int
version = 1

readMachine :: FilePath -> IO Machine
readMachine path = B.readFile path >>= either (fail . ((path ++ ": ") ++)) pure . eitherDecodeStrict'

stateFile :: Machine -> FilePath
stateFile m = stateDirectory m </> "reservations.json"

-- Every operation holds the lock: a start cannot race a retirement.
locked :: Machine -> IO a -> IO a
locked m action = do
  createDirectoryIfMissing True (stateDirectory m)
  setFileMode (stateDirectory m) 0o700
  withFileLock (stateDirectory m </> "lock") Exclusive (const action)

-- A reservation book that cannot be read is never taken for an empty one:
-- that would hand the same IDs to another worker.
load :: Machine -> IO Book
load m =
  readHeld version parseJSON (stateFile m) >>= \case
    Absent -> pure Map.empty
    Held book -> pure book
    Unusable reason -> fail (stateFile m ++ ": unusable, refusing to allocate: " ++ reason)

save :: Machine -> Book -> IO ()
save m book = do
  file <- privateFile (stateFile m)
  write Durable (Just 0o600) file (encodeState version book)

-- IDs that no worker may use: configured exclusions and the subordinate
-- ranges of users in /etc/subuid and /etc/subgid.
forbiddenRanges :: Machine -> IO [Range]
forbiddenRanges m = do
  subordinate <- forM ["/etc/subuid", "/etc/subgid"] $ \path ->
    maybe [] (parseSubordinate . B.unpack) <$> optionalFile (readRegularFile path)
  pure (excluded m ++ concat subordinate)

-- Reserved IDs a worker needs: its own range and its Pod slots.
required :: Declared -> Integer
required d = slotSize * (slots d + 1)

conflicts :: Book -> [Range] -> Text -> [Range] -> [String]
conflicts book forbidden unit ranges =
  [ "worker " ++ T.unpack unit ++ " overlaps " ++ what
  | s <- ranges,
    (what, other) <- [("an excluded or subordinate range", f) | f <- forbidden] ++ [("worker " ++ T.unpack u, o) | (u, o') <- Map.toList book, u /= unit, o <- segments o'],
    not (Policy.apart s other)
  ]

freeSpace :: Machine -> Book -> [Range] -> [Range]
freeSpace m book forbidden = aligned (subtractAll (pool m) (forbidden ++ concatMap segments (Map.elems book)))

-- What the reservation of a declared worker becomes, or why it cannot.
plan :: Machine -> [Range] -> Book -> Text -> Declared -> Either String [Range]
plan m forbidden book unit declared = do
  let have = maybe [] segments (Map.lookup unit book)
      missing = slotSize * Policy.growth (total have `div` slotSize) (required declared `div` slotSize)
  when (contiguous declared && length have > 1) $
    Left ("worker " ++ T.unpack unit ++ " has a fragmented reservation; host isolation needs one contiguous range. Retire and recreate it.")
  grown <-
    either (\e -> Left ("cannot reserve IDs for worker " ++ T.unpack unit ++ ": " ++ e)) Right $
      allocate (contiguous declared) missing have (freeSpace m book forbidden)
  unless (Policy.preserves have grown) $ Left ("growth would move the reserved IDs of worker " ++ T.unpack unit)
  let found = conflicts book forbidden unit grown
      others = concatMap segments (Map.elems (Map.delete unit book))
  unless (null found) $ Left (intercalate "; " found)
  unless (Policy.disjoint (sortOn first (grown ++ others))) $
    Left ("the new reservation of worker " ++ T.unpack unit ++ " would overlap another")
  pure grown

-- Follow the same order before a switch and at each allocation, whoever
-- takes the lock first. An existing host-mode worker can grow only into
-- the space immediately after its range. Leave it free even if another
-- worker starts first. Only the caller's reservation is written.
proposals :: Machine -> [Range] -> Book -> [(Text, Either String [Range])]
proposals m forbidden book = snd (mapAccumL place forbidden ordered)
  where
    ordered = sortOn (\(u, d) -> (not (contiguous d), Map.notMember u book)) (Map.toList (workers m))
    place unavailable (u, d) =
      let result = plan m unavailable book u d
          taken
            | maybe 0 (total . segments) (Map.lookup u book) >= required d = unavailable
            | otherwise = either (const unavailable) (++ unavailable) result
       in (taken, (u, result))

-- Reserves or grows the IDs of a declared worker and returns its segments.
reserve :: Machine -> Text -> Inventory -> IO [Range]
reserve m unit inv = do
  now <- getCurrentTime
  result <- locked m $ do
    book <- load m
    forbidden <- forbiddenRanges m
    proposed <- maybe (fail ("worker " ++ T.unpack unit ++ " is not declared on this machine")) pure (lookup unit (proposals m forbidden book))
    grown <- either fail pure proposed
    let existing = Map.lookup unit book
        -- A storage move does not prove that the old disk was erased.
        recorded = inv {paths = nubOrd (paths inv ++ maybe [] (paths . inventory) existing)}
        entry = case existing of
          Just r -> r {segments = grown, unusedSince = Nothing, inventory = recorded}
          Nothing -> Reservation grown now Nothing recorded
        book' = Map.insert unit entry book
    when (existing /= Just entry) $ save m book'
    pure (grown, book')
  publish m (snd result)
  pure (fst result)

-- A disabled worker needs no new IDs but can still return with its data.
kept :: Machine -> Text -> Bool
kept m u = Map.member u (workers m) || u `elem` disabled m

data Subordinate = Subordinate {owned :: [(Text, Range)], automatic :: [Text]}

instance FromJSON Subordinate where
  parseJSON = withObject "subordinate IDs" $ \o -> Subordinate <$> (o .: "ranges" >>= traverse range) <*> o .: "automatic"
    where
      range = withObject "subordinate range" $ \o -> do
        r <- Range <$> o .: "first" <*> o .: "count"
        (,r) <$> o .: "owner"

-- What the NixOS users script will give to users with automatic ranges: the
-- saved one, or the lowest that no user ever had. It assigns new ones in no
-- particular order.
automaticRanges :: [Text] -> IO [(Text, Range)]
automaticRanges [] = pure []
automaticRanges users = do
  let path = "/var/lib/nixos/auto-subuid-map"
  saved <- optionalFile (readRegularFile path) >>= maybe (pure Map.empty) (either (fail . ((path ++ ": ") ++)) pure . (>>= parseEither (traverse number)) . eitherDecodeStrict')
  let known = Map.restrictKeys saved (Set.fromList users)
      new = length users - Map.size known
      free = filter (`notElem` Map.elems saved) [100000, 100000 + slotSize ..]
  pure [(u, Range n slotSize) | (u, n) <- Map.toList known ++ map ("a new user with an automatic range",) (take new free)]
  where
    -- Older versions of Perl wrote them as strings.
    number (String s) = maybe (fail "not a number") pure (readMaybe (T.unpack s))
    number v = parseJSON v

-- Before a switch: IDs of a worker must not go to anyone else, and every
-- declared worker must get the IDs that it needs. An activation would succeed,
-- and the worker fail at its next start. This only reads.
-- A removed worker's reservation does not refuse the switch: a rollback that
-- removes a worker again must be able to restore what had its IDs before.
checkDeclared :: FilePath -> Machine -> IO ()
checkDeclared path m = do
  book <- load m
  declared <- B.readFile path >>= either (fail . ((path ++ ": ") ++)) pure . eitherDecodeStrict'
  others <- (owned declared ++) <$> automaticRanges (automatic declared)
  let found reservations =
        nubOrd
          [ "  worker " ++ T.unpack u ++ " reserves " ++ shown s ++ ", " ++ T.unpack owner ++ " gets " ++ shown r
          | (u, held) <- Map.toList reservations,
            s <- segments held,
            (owner, r) <- others,
            count r > 0,
            overlaps s r
          ]
      (live, removed) = Map.partitionWithKey (\u _ -> kept m u) book
      report title problems = unless (null problems) $ mapM_ (hPutStrLn stderr) (title : problems)
  report "Warning: removed Kubernetes workers still reserve host IDs of others. Release them with idr-kubernetes-ids retire." (found removed)
  report "This configuration gives host IDs of Kubernetes workers to others. Choose free IDs for the conflicting accounts, subordinate ranges, containers or Nix builds." (found live)
  unless (null (found live)) exitFailure
  let forbidden = nubOrd (excluded m ++ [r | (_, r) <- others, count r > 0])
      impossible = ["  " ++ why | (_, Left why) <- proposals m forbidden book]
  report "These Kubernetes workers cannot reserve their host IDs. Lower podSlots, extend idr.kubernetes-node.ids.ranges, or retire and recreate the worker." impossible
  unless (null impossible) exitFailure
  where
    shown r = show (first r) ++ "-" ++ show (end r - 1)

-- Records since when each reservation is absent from the configuration
-- and rewrites the metrics.
refresh :: Machine -> IO ()
refresh m = do
  now <- getCurrentTime
  book <- locked m $ do
    book <- load m
    let mark unit r
          | kept m unit = r {unusedSince = Nothing}
          | otherwise = r {unusedSince = Just (fromMaybe now (unusedSince r))}
        book' = Map.mapWithKey mark book
    when (fmap unusedSince book' /= fmap unusedSince book) (save m book')
    pure book'
  publish m book

data Summary = Summary
  { capacity :: Integer,
    allocated :: Integer,
    available :: Integer,
    largest :: Integer,
    conflicted :: [Text]
  }

summarize :: Machine -> Book -> [Range] -> Summary
summarize m book forbidden =
  Summary
    { capacity = total (aligned (subtractAll (pool m) forbidden)),
      allocated = total (concatMap segments (Map.elems book)),
      available = total free,
      largest = maximum (0 : map count free),
      conflicted = [u | (u, r) <- Map.toList book, not (null (conflicts book forbidden u (segments r)))]
    }
  where
    free = freeSpace m book forbidden

publish :: Machine -> Book -> IO ()
publish m book = do
  now <- getCurrentTime
  forbidden <- forbiddenRanges m
  let s = summarize m book forbidden
      metric name labels value = name ++ labels ++ " " ++ show (value :: Integer)
      kinds name value = [metric name ("{kind=\"" ++ k ++ "\"}") value | k <- ["uid", "gid"]]
      unit u = "{unit=\"" ++ T.unpack u ++ "\"}"
      age r = maybe 0 (\t -> floor (diffUTCTime now t)) (unusedSince r)
      text =
        unlines $
          kinds "idr_kubernetes_ids_capacity" (capacity s)
            ++ kinds "idr_kubernetes_ids_allocated" (allocated s)
            ++ kinds "idr_kubernetes_ids_available" (available s)
            ++ kinds "idr_kubernetes_ids_largest_free" (largest s)
            ++ [metric "idr_kubernetes_ids_default_worker" "" (required (Declared (defaultSlots m) False))]
            ++ concat
              [ [ metric "idr_kubernetes_ids_reserved" (unit u) (total (segments r)),
                  metric "idr_kubernetes_ids_declared" (unit u) (if kept m u then 1 else 0),
                  metric "idr_kubernetes_ids_unused_seconds" (unit u) (age r),
                  metric "idr_kubernetes_ids_conflict" (unit u) (if u `elem` conflicted s then 1 else 0)
                ]
              | (u, r) <- Map.toList book
              ]
  file <- privateFile (metricsFile m)
  write Atomic (Just 0o644) file (B.pack text)

status :: Machine -> Bool -> IO ()
status m json = do
  book <- locked m (load m)
  forbidden <- forbiddenRanges m
  now <- getCurrentTime
  let s = summarize m book forbidden
      entry (u, r) =
        object
          [ "unit" .= u,
            "declared" .= kept m u,
            "segments" .= segments r,
            "reserved" .= total (segments r),
            "created" .= created r,
            "unusedSince" .= unusedSince r,
            "unusedSeconds" .= maybe (0 :: Integer) (\t -> floor (diffUTCTime now t)) (unusedSince r),
            "conflict" .= (u `elem` conflicted s)
          ]
      doc =
        object
          [ "capacity" .= capacity s,
            "allocated" .= allocated s,
            "available" .= available s,
            "largestFree" .= largest s,
            "workers" .= map entry (Map.toList book)
          ]
  if json
    then BL.putStr (Pretty.encodePretty doc) >> putStrLn ""
    else do
      putStrLn ("capacity " ++ show (capacity s) ++ ", allocated " ++ show (allocated s) ++ ", available " ++ show (available s) ++ ", largest free " ++ show (largest s))
      forM_ (Map.toList book) $ \(u, r) ->
        putStrLn $
          T.unpack u
            ++ ": "
            ++ show (total (segments r))
            ++ " IDs in "
            ++ intercalate ", " [show (first x) ++ "+" ++ show (count x) | x <- segments r]
            ++ (if kept m u then "" else maybe "" (\t -> ", unused since " ++ show t) (unusedSince r))
            ++ (if u `elem` conflicted s then ", CONFLICT" else "")

-- Releases a worker's IDs after verifying that nothing can still use them.
-- Without confirmation it only reports the evidence. A recorded path that is
-- absent or empty may only be unmounted, so the operator names those whose
-- data is really gone.
retire :: Machine -> Text -> [FilePath] -> Bool -> IO ()
retire m unit erased confirmed = locked m $ do
  book <- load m
  r <- maybe (fail ("no reservation for worker " ++ T.unpack unit)) pure (Map.lookup unit book)
  let declared = kept m unit
      ranges = segments r
  running <- filterM active (units (inventory r))
  inits <- readDescriptionOf unit >>= filterM alive . maybe [] (maybe [] pure . live)
  processes <- occupants ranges
  mounts <- mountsUnder (paths (inventory r))
  storage <- mapM (scan ranges erased) (paths (inventory r))
  let clean = all (== Right []) storage
      report = do
        putStrLn ("worker " ++ T.unpack unit ++ ": " ++ show (total ranges) ++ " IDs in " ++ intercalate ", " [show (first x) ++ "+" ++ show (count x) | x <- ranges])
        putStrLn ("  declared in this configuration: " ++ yesNo declared)
        putStrLn ("  active units: " ++ list (map T.unpack running))
        putStrLn ("  init of its namespaces: " ++ list (map (show . initPid) inits))
        putStrLn ("  processes with these IDs: " ++ list (map show processes))
        putStrLn ("  mounts below recorded paths: " ++ list mounts)
        forM_ (zip (paths (inventory r)) storage) $ \(path, found) ->
          putStrLn ("  " ++ path ++ ": " ++ either ("uncertain: " ++) (\fs -> case fs of [] -> "no files with these IDs"; f : _ -> (if length fs >= enough then "at least " else "") ++ show (length fs) ++ " files with these IDs, e.g. " ++ f) found)
        putStrLn "  external storage, snapshots and grants outside these paths are not checked: revoke or fence them first."
      decision = Policy.release declared (not (null running && null inits)) (not (null processes)) (not (null mounts)) clean confirmed
  report
  if decision
    then do
      -- What a stopped worker left in /run. Its pins would keep namespaces
      -- with the released IDs.
      unpinAll unit
      removeIfExists (runtimeFile unit)
      save m (Map.delete unit book)
      putStrLn ("released the IDs of worker " ++ T.unpack unit)
      publish m (Map.delete unit book)
    else do
      if Policy.release declared (not (null running && null inits)) (not (null processes)) (not (null mounts)) clean True
        then putStrLn "Evidence is complete. Run again with --confirm to release the IDs."
        else hPutStrLn stderr "Keeping the reservation: the evidence above is incomplete or shows use."
      exitFailure
  where
    yesNo b = if b then "yes" else "no"
    list [] = "none"
    list xs = intercalate ", " (take 10 xs)
    active name = do
      (code, state, err) <- readProcessWithExitCode "systemctl" ["is-active", "--", T.unpack name ++ ".service"] ""
      case code of
        ExitSuccess -> pure True
        ExitFailure 3 -> pure (words state `notElem` [["inactive"], ["failed"]])
        ExitFailure 4 -> pure False -- unknown unit
        _ -> fail ("cannot check " ++ T.unpack name ++ ": " ++ err)

inRanges :: [Range] -> Integer -> Bool
inRanges ranges n = any (\r -> first r <= n && n < end r) ranges

-- Processes whose real, effective, saved or file system IDs lie in the ranges.
occupants :: [Range] -> IO [Integer]
occupants ranges = do
  entries <- listDirectory "/proc"
  fmap concat . forM (filter (all (`elem` ['0' .. '9'])) entries) $ \pid -> do
    found <-
      (Just <$> B.readFile ("/proc" </> pid </> "status")) `catchIOError` \e ->
        -- Only a process that exited is no evidence of use.
        if ioe_errno e `elem` [Just n | Errno n <- [eNOENT, eSRCH]] then pure Nothing else ioError e
    let ids = concat [map read (drop 1 (words (B.unpack l))) | text <- maybe [] pure found, l <- B.lines text, any (`B.isPrefixOf` l) ["Uid:", "Gid:"]]
    pure [read pid | any (inRanges ranges) ids]

mountsUnder :: [FilePath] -> IO [FilePath]
mountsUnder roots = do
  table <- B.readFile "/proc/self/mountinfo"
  let points = mapMaybe (fmap B.unpack . (\ws -> if length ws > 4 then Just (ws !! 4) else Nothing) . B.words) (B.lines table)
      under root p = (root ++ "/") `isPrefixOf` p
  pure [p | p <- points, any (`under` p) roots]

-- Files owned by IDs in the ranges, stopping at other file systems. Left
-- when the walk cannot finish, which keeps the reservation.
scan :: [Range] -> [FilePath] -> FilePath -> IO (Either String [FilePath])
scan ranges erased root = do
  top <- optionalFile (getSymbolicLinkStatus root)
  empty <- maybe (pure False) (\st -> if isDirectory st then null <$> listDirectory root else pure False) top
  case top of
    Just st | not (isDirectory st) -> pure (Left "expected a directory")
    -- Even an erased mount point can still belong to the worker.
    Just st | not empty || root `elem` erased -> do
      result <- try (walk (deviceID st) root st []) :: IO (Either SomeException [FilePath])
      pure (either (Left . show) Right result)
    _
      | root `elem` erased -> pure (Right [])
      | otherwise -> pure (Left ((if empty then "empty" else "absent") ++ ". Mount it, or pass --absent " ++ root ++ " if its data was erased"))
  where
    -- A few files decide. The rest of the tree need not be read.
    walk device path st found
      | isDirectory st && deviceID st /= device = fail ("another file system is mounted at " ++ path)
      | isDirectory st = listDirectory path >>= foldM next mine . sort
      | otherwise = pure mine
      where
        mine = found ++ [path | inRanges ranges (fromIntegral (fileOwner st)) || inRanges ranges (fromIntegral (fileGroup st))]
        next seen name
          | length seen >= enough = pure seen
          | otherwise = getSymbolicLinkStatus (path </> name) >>= \child -> walk device (path </> name) child seen

enough :: Int
enough = 10
