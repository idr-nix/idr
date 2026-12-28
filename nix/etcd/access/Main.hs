{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- The RBAC service creates users and their request permissions before
-- entering this loop. Only the corresponding service prefixes are dynamic.
module Main where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently_, race_)
import Control.Concurrent.STM
import Control.Exception (Exception, IOException, catch, throwIO)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Base64 qualified as Base64
import Data.ByteString.Char8 qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isNothing)
import Data.Set (Set)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as UTF8
import GHC.Clock (getMonotonicTime)
import GHC.Generics (Generic)
import IDR.Mesh.Identity (lowerHex)
import Policy qualified as P
import System.Environment (getArgs, lookupEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.IO (BufferMode (LineBuffering), hPutStrLn, hSetBuffering, stderr)
import System.IO.Error (tryIOError)
import System.Posix.Process (childSystemTime, childUserTime, getProcessTimes, systemTime, userTime)
import System.Posix.Unistd (SysVar (ClockTick), getSysVar)
import System.Process
import System.Timeout (timeout)
import Text.Read (readMaybe)

settings :: Value -> Parser [P.Enrollment]
settings = withObject "controller settings" $ \o -> do
  roles <- o .: "roles" :: Parser (Map Text Object)
  members <- traverse (.:? "meshAccess") roles
  let enrolled = M.mapMaybe id members
  unless (all (\(name, e) -> name == P.user e && name /= "root") (M.toList enrolled)) (fail "Invalid mesh role")
  unless (length enrolled == S.size (S.fromList (map P.requestKey (M.elems enrolled)))) (fail "Duplicate mesh machine")
  pure (M.elems enrolled)

-- The root password never appears on the command line or in diagnostics.
-- The only transaction values are verified controller records.
command :: [String] -> String -> (Object -> Parser a) -> IO a
command args input parse = do
  (status, out, _) <- readProcessWithExitCode "etcdctl" args input
  unless (status == ExitSuccess) (fail ("etcdctl " ++ unwords (take 2 args) ++ " failed"))
  maybe (fail "Invalid etcd response") pure (decodeStrict' (UTF8.encodeUtf8 (T.pack out)) >>= parseMaybe parse)

bytes :: Text -> Parser ByteString
bytes = either (const (fail "Expected base64")) pure . Base64.decode . UTF8.encodeUtf8

keyOf :: Object -> Parser Text
keyOf kv = do
  key <- kv .: "key" >>= bytes
  either (const (fail "Invalid access key")) pure (UTF8.decodeUtf8' key)

data Entry = Entry {revision :: Integer, value :: ByteString}

type Snapshot = Map Text Entry

snapshot :: Text -> IO (Integer, Snapshot)
snapshot path = command ["get", "--prefix", "--", T.unpack path] "" $ \o -> do
  rev <- o .: "header" >>= (.: "revision")
  items <- o .:? "kvs" .!= []
  count <- o .:? "count" .!= 0
  more <- o .:? "more" .!= False
  when (more || count /= length items) (fail "Incomplete etcd snapshot")
  entries <-
    mapM
      ( \kv -> do
          key <- keyOf kv
          entry <- Entry <$> kv .: "mod_revision" <*> (kv .:? "value" .!= "" >>= bytes)
          pure (key, entry)
      )
      items
  pure (rev, M.fromList entries)

-- The accepted grant is written before changing etcd auth. If the host
-- disappears, its request becomes invalid, or an update is interrupted,
-- the next pass finishes this grant. Only the controller can write it.
data Accepted = Accepted
  { version :: Int,
    cluster :: Text,
    ipv6Prefix :: Text,
    machine :: Text,
    user :: Text,
    reset :: Maybe Text,
    floorGeneration :: Integer,
    grant :: Maybe P.Grant,
    requestRevision :: Integer
  }
  deriving (Generic, FromJSON, ToJSON, Eq)

directory :: P.Enrollment -> Text
directory = fst . T.breakOnEnd "/" . P.requestKey

store :: Snapshot -> [Text] -> Text -> Accepted -> IO ()
store state keys key accepted = do
  let compareKey k = "mod(\"" ++ T.unpack k ++ "\") = \"" ++ show (maybe 0 revision (M.lookup k state)) ++ "\""
      json a = UTF8.decodeUtf8 (BL.toStrict (encode a))
      -- txn parses a quoted string as a single put argument.
      quoted = T.unpack (json (json accepted))
      input = unlines (map compareKey keys ++ ["", "put " ++ T.unpack key ++ " " ++ quoted, "", ""])
  done <- command ["txn"] input (\o -> o .:? "succeeded" .!= False)
  unless done (fail "Mesh request changed during reconciliation")

data Outcome = Done Bool Bool | Failed | Invalid deriving (Eq)

data InvalidRecord = InvalidRecord String deriving (Show)

instance Exception InvalidRecord

-- A missing role or a fresh, unauthenticated cluster needs the RBAC
-- service's static bootstrap. A failed RPC alone proves neither.
data Bootstrap = Bootstrap String deriving (Show)

instance Exception Bootstrap

checkEnrollment :: Map Text P.Enrollment -> IO ()
checkEnrollment owners = do
  enabled <- command ["auth", "status"] "" (\o -> o .:? "enabled" .!= False)
  unless enabled (throwIO (Bootstrap "etcd authentication disabled"))
  let expected = S.fromList (map P.user (M.elems owners))
      checkList kind field = do
        names <- command [kind, "list"] "" (\o -> o .:? field .!= [])
        unless (expected `S.isSubsetOf` S.fromList names) (throwIO (Bootstrap ("Missing etcd " ++ kind)))
  checkList "role" "roles"
  checkList "user" "users"

reconcile :: Bool -> Snapshot -> P.Enrollment -> IO Outcome
reconcile audit state e = do
  let request = P.requestKey e
      accepted = directory e <> "accepted"
      manual = directory e <> "floor"
      parse name f v = maybe (throwIO (InvalidRecord name)) pure (f v.value)
      matches a = a.cluster == P.cluster e && a.ipv6Prefix == P.ipv6Prefix e && a.machine == P.machine e && a.user == P.user e
  old <- traverse (parse "accepted mesh access" decodeStrict') (M.lookup accepted state)
  unless (all (\a -> a.version == 1 && a.floorGeneration >= 0) old) (throwIO (InvalidRecord "accepted grant format"))
  raised <- traverse (parse "minimum generation" (readMaybe . BS.unpack . BS.strip)) (M.lookup manual state)
  when (any (< 0) raised) (throwIO (InvalidRecord "negative minimum generation"))
  let bound = old >>= \a -> if matches a then Just a else Nothing
      trusted = bound >>= \a -> if a.reset == P.reset e then Just a else Nothing
      previous = trusted >>= grant
      minimumAllowed = P.floorFor e (max (fromMaybe 0 raised) (maybe 0 floorGeneration bound)) previous
      fallback = case previous of
        Just g | P.generation g >= minimumAllowed -> (Just g, maybe 0 requestRevision trusted)
        _ -> (Nothing, 0)
  ((desired, rev), rejected) <- case M.lookup request state of
    Nothing -> pure (fallback, False)
    Just entry | entry.revision == snd fallback -> pure (fallback, False)
    Just entry -> do
      let reject reason = do
            hPutStrLn stderr ("Mesh access " ++ T.unpack (P.user e) ++ " revision " ++ show entry.revision ++ ": rejected: " ++ reason)
            pure (fallback, True)
      P.verify e entry.value >>= \case
        Left reason -> reject reason
        Right g
          | P.accept e minimumAllowed previous g -> pure ((Just g, entry.revision), False)
          | otherwise -> reject "generation below floor"
  let next =
        Accepted
          1
          (P.cluster e)
          (P.ipv6Prefix e)
          (P.machine e)
          (P.user e)
          (P.reset e)
          (P.floorFor e minimumAllowed desired)
          desired
          rev
  -- During initial adoption the old agent may not yet publish at all.
  -- Preserve its static service ranges only until the first accepted
  -- request or an explicit minimum. Every signed grant has an accepted
  -- record before the first service permission is granted.
  let adopting = isNothing old && isNothing desired && minimumAllowed == 0
  changed <-
    if adopting
      then pure False
      else do
        -- A machine writing its mailbox cannot delay a revocation requested
        -- by the controller. Compare the mailbox only when accepting a grant.
        let revoke = isNothing desired && (minimumAllowed > 0 || (old >>= reset) /= P.reset e)
        when (old /= Just next) (store state (manual : accepted : [request | not revoke]) accepted next)
        if audit || old /= Just next then apply e desired else pure False
  pure (Done changed rejected)

permissions :: P.Enrollment -> Object -> Parser (Map Text Int)
permissions e result = do
  current <- result .:? "perm" .!= []
  let prefix = UTF8.encodeUtf8 (P.servicePrefix e)
      one perm = do
        key <- perm .: "key" >>= bytes
        end <- perm .:? "range_end" .!= "" >>= bytes
        kind <- perm .:? "permType" .!= 0
        pure $ do
          name <- BS.stripPrefix prefix key >>= BS.stripSuffix "/"
          id' <- either (const Nothing) Just (UTF8.decodeUtf8' name)
          if lowerHex 12 id' && end == BS.init key <> "0" then Just (id', kind) else Nothing
  M.fromList . catMaybes <$> mapM one current

apply :: P.Enrollment -> Maybe P.Grant -> IO Bool
apply e desired = do
  let role = T.unpack (P.user e)
      target identifier = T.unpack (P.servicePrefix e <> identifier <> "/")
      update args = command ("role" : args) "" (const (pure ()))
      rights g = M.union (M.fromSet (const 2) (P.writes g)) (M.fromSet (const 0) (P.reads g))
      wanted = maybe M.empty rights desired
  actual <- command ["role", "get", "--", role] "" (permissions e)
  forM_ (M.keys (M.difference actual wanted)) $ \name ->
    update ["revoke-permission", "--prefix", "--", role, target name]
  -- etcd replaces a grant for the same range without a revoke interval.
  forM_ (M.toList (M.differenceWith (\a b -> if a == b then Nothing else Just a) wanted actual)) $ \(name, access) ->
    update ["grant-permission", "--prefix", "--", role, if access == 2 then "readwrite" else "read", target name]
  when (actual /= wanted) $
    hPutStrLn stderr ("Reconciled mesh access for " ++ role ++ " (" ++ show (M.size wanted) ++ " service ranges)")

  pure (actual /= wanted)

events :: Value -> Parser [Text]
events = withObject "watch result" $ \o -> do
  canceled <- o .:? "Canceled" .!= False
  when canceled (fail "Canceled watch")
  items <- o .:? "Events" .!= []
  mapM (\event -> event .: "kv" >>= keyOf) items

watch :: Text -> Integer -> Map Text Text -> TVar (Set Text) -> IO ()
watch path rev watched dirty = do
  let ctl = proc "etcdctl" ["watch", "--prefix", "--rev=" ++ show (rev + 1), T.unpack path]
  withCreateProcess (ctl {std_in = NoStream, std_out = CreatePipe}) $ \_ output _ _ -> do
    input <- maybe (fail "Missing etcd watch output") pure output
    forever $ do
      line <- BS.hGetLine input
      changed <- maybe (fail "Interrupted etcd watch") pure (decodeStrict' line >>= parseMaybe events)
      atomically (modifyTVar' dirty (\pending -> foldr S.insert pending [m | key <- changed, Just m <- [M.lookup key watched]]))

-- Time a complete batch, including all child processes. Delivery to
-- the collector must not delay repairs.
measure :: Bool -> String -> Int -> (a -> [Outcome]) -> IO a -> IO a
measure False _ _ _ work = work
measure True phase count outcomes work = do
  let cpu = do
        t <- getProcessTimes
        pure (sum [realToFrac (f t) | f <- [userTime, systemTime, childUserTime, childSystemTime]] :: Double)
  start <- getMonotonicTime
  before <- cpu
  result <- tryIOError work
  void . tryIOError . timeout 50000 $ do
    elapsed <- subtract start <$> getMonotonicTime
    used <- subtract before <$> cpu
    ticks <- getSysVar ClockTick
    let states = either (const [Failed]) outcomes result
    BS.hPutStrLn stderr . BL.toStrict . encode $
      object
        [ "event" .= ("idr-mesh-access" :: String),
          "phase" .= phase,
          "count" .= count,
          "seconds" .= elapsed,
          "cpu" .= (used / fromIntegral ticks),
          "success" .= (Failed `notElem` states && Invalid `notElem` states),
          "changed" .= length [() | Done True _ <- states],
          "rejected" .= length [() | Done _ True <- states]
        ]
  either throwIO pure result

-- Watches only wake the reconciler. A complete read at one revision is
-- authoritative, including for a burst of requests while a host switches.
monitor :: Bool -> Text -> Map Text P.Enrollment -> IO ()
monitor metrics path owners = do
  let watched = M.fromList [(key, name) | (name, e) <- M.toList owners, key <- [P.requestKey e, directory e <> "floor"]]
      fetch count scope = measure metrics "snapshot" count (const []) (snapshot scope)
      repair audit state entries =
        measure metrics "reconcile" (M.size entries) M.elems $
          M.traverseWithKey
            ( \name e ->
                let report outcome message = do
                      hPutStrLn stderr ("Mesh access " ++ T.unpack (P.user e) ++ ": " ++ message)
                      pure outcome
                 in reconcile (S.member name audit) state e
                      `catch` (\(InvalidRecord what) -> report Invalid ("invalid " ++ what))
                      `catch` (\ex -> report Failed (show (ex :: IOException)))
            )
            entries
  checkEnrollment owners
  (rev, first) <- fetch (M.size owners) path
  dirty <- newTVarIO S.empty
  deadline <- registerDelay 300000000
  let loop result = do
        let failed = M.keysSet (M.filter (== Failed) result)
        unless (S.null failed) $ do
          checkEnrollment owners
          threadDelay 2000000
          atomically (modifyTVar' dirty (S.union failed))
        active <- atomically $ do
          due <- readTVar deadline
          changed <- readTVar dirty
          check (due || not (S.null changed))
          pure (not due)
        when active $ do
          threadDelay 200000
          changed <- atomically (swapTVar dirty S.empty)
          let entries = M.restrictKeys owners changed
              scope = case M.elems entries of
                [e] -> directory e
                _ -> path
          (_, state) <- fetch (M.size entries) scope
          repair failed state entries >>= loop
  race_ (watch path rev watched dirty) (repair (M.keysSet owners) first owners >>= loop)

main :: IO ()
main = do
  hSetBuffering stderr LineBuffering
  [file] <- getArgs
  metrics <- (== Just "1") <$> lookupEnv "IDR_MESH_ACCESS_METRICS"
  raw <- BS.readFile file
  entries <- maybe (fail "Invalid mesh enrollment") pure (decodeStrict' raw >>= parseMaybe settings)
  let groups = M.fromListWith M.union [("/idr/mesh/" <> P.ipv6Prefix e <> "/access/", M.singleton (P.machine e) e) | e <- entries]
      run (prefix, group) =
        forever $
          monitor metrics prefix group `catch` \ex -> do
            hPutStrLn stderr ("Mesh access controller reconnecting: " ++ show (ex :: IOException))
            threadDelay 2000000
  mapConcurrently_ run (M.toList groups)
