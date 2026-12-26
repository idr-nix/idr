module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS
import Data.IORef
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as Text
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (Atomic), privateFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.LiveKit.SIP.Api qualified as Api
import IDR.LiveKit.SIP.Registry
import IDR.LiveKit.SIP.Types
import MAlonzo.Code.IDR.LiveKit.SIP.Foreign qualified as Kernel
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)

-- An unscoped LiveKit rule matches every trunk, even one added later.
data References = All | Selected (Set Text)

references :: [Object] -> IO References
references rules = do
  lists <- mapM (\o -> field o "trunk_ids") rules
  pure $ if any null lists then All else Selected (Set.fromList (concat lists))

uses :: References -> Text -> Bool
uses All _ = True
uses (Selected names) ident = Set.member ident names

-- Check the entire plan before writing. An application may also choose a
-- specific number beneath a catch-all, or vice versa. Both alter routing.
preflight :: Groups Text -> Groups Object -> Groups Object -> IO References
preflight owned desired inventory = do
  let ours = Set.fromList [Resource (kindOf key) ident | (key, ident) <- Map.toList owned]
      external = Map.withoutKeys inventory ours
      collect k = Map.elems . Map.filterWithKey (\key _ -> kindOf key == k)
  -- DeleteSIPTrunk addresses both kinds. A legacy application trunk may
  -- appear in both inventories; a controller-created trunk never should.
  forM_ (Set.toList ours) $ \(Resource k ident) ->
    when
      (k /= Dispatch && Map.member (Resource Inbound ident) inventory && Map.member (Resource Outbound ident) inventory)
      $ fail "LiveKit SIP trunk ID collision"
  names <- fmap (Map.fromListWith Set.union) $ forM (Map.toList inventory) $ \(Resource k ident, body) -> do
    name <- field body "name"
    pure (Resource k name, Set.singleton ident)
  numbers <- mapM (\body -> field body "numbers" :: IO [Text]) (collect Inbound external)
  let assigned = Set.fromList (concat numbers)
  forM_ (Map.toList desired) $ \(key, body) -> do
    let k = kindOf key
        known = Map.lookup key owned
        here = known >>= (\ident -> Map.lookup (Resource k ident) inventory)
    name <- field body "name"
    let matches = Map.findWithDefault Set.empty (Resource k name) names
    unless (matches == maybe Set.empty Set.singleton known || Set.null matches) $
      fail ("LiveKit name collision for " ++ label key)
    when (isJust known && not (isJust here)) $
      fail ("Missing owned ID for " ++ label key)
    when (k == Inbound && not (null numbers) && here /= Just body) $ do
      wanted <- field body "numbers"
      when (any null numbers || null wanted || any (`Set.member` assigned) (wanted :: [Text])) $
        fail ("Inbound number collision for " ++ label key)
  references (collect Dispatch external)

resolve :: Groups Text -> Resource -> Object -> IO Object
resolve ids key obj | kindOf key == Dispatch = do
  trunks <- field obj "trunk_ids"
  when (null trunks) (fail "A managed rule needs at least one inbound trunk")
  found <- forM (trunks :: [Text]) $ \name ->
    maybe (fail ("Unresolved trunk for " ++ label key)) pure (Map.lookup (Resource Inbound name) ids)
  pure (KM.insert "trunk_ids" (toJSON found) obj)
resolve _ _ obj = pure obj

-- A creation is the only non-idempotent operation. A lost reply leaves
-- the mesh intent in place; no later owner can repeat the create or claim
-- an existing ID by name. A confirmed rejection clears the intent.
create :: Writer -> Api.Api -> Snapshot -> Resource -> Object -> IO Snapshot
create writer api ledger key obj = do
  nonce <- T.strip <$> Text.readFile "/proc/sys/kernel/random/uuid"
  let old = ledger.state
      intent = old {pending = Just (T.pack (label key) <> " " <> nonce)}
  marked <- publish writer ledger intent
  owns writer marked
  Api.create api (kindOf key) obj >>= \case
    Left status -> do
      _ <- publish writer marked old
      fail ("LiveKit rejected create of " ++ label key ++ " with HTTP " ++ show status)
    Right ident -> do
      logLine ("Created LiveKit " ++ label key ++ " " ++ T.unpack ident ++ " for intent " ++ T.unpack nonce)
      publish writer marked old {ids = Map.insert key ident old.ids}

change :: Writer -> Api.Api -> IORef Int -> Groups Object -> References -> Snapshot -> (Resource, Object) -> IO Snapshot
change writer api writes inventory foreignRules ledger (key, raw) = do
  let k = kindOf key
      known = Map.lookup key ledger.state.ids
      here = known >>= (\ident -> Map.lookup (Resource k ident) inventory)
  body <- resolve ledger.state.ids key raw
  let action = Kernel.decide (isJust known) (isJust here) True (here /= Just body) False False
  when (action /= Keep) $ do
    -- A password rotation preserves the routes of rules referring to this
    -- trunk. A new set of numbers could instead take over unrelated calls.
    let changed fieldName = (here >>= KM.lookup fieldName) /= KM.lookup fieldName body
        referenced = case k of
          Inbound -> uses foreignRules (maybe "" id known) && any changed ["numbers", "allowed_numbers", "allowed_addresses"]
          Outbound -> False
          Dispatch -> False
    when referenced $ fail (label key ++ " is referenced by an external rule")
    when (k == Dispatch) $ do
      trunks <- field body "trunk_ids"
      when (any (uses foreignRules) (trunks :: [Text])) $
        fail ("Foreign dispatch rule collision for " ++ label key)
    modifyIORef' writes (+ 1)
  case (action, known) of
    (Keep, _) -> pure ledger
    (Create, Nothing) -> create writer api ledger key body
    (Update, Just ident) -> do
      owns writer ledger
      Api.update api k ident body
      pure ledger
    _ -> fail ("Missing owned ID for " ++ label key)

retire :: Writer -> Api.Api -> IORef Int -> Groups Object -> References -> Snapshot -> (Resource, Text) -> IO Snapshot
retire writer api writes inventory refs ledger (key, ident) = do
  let k = kindOf key
      owned = Map.lookup key ledger.state.ids == Just ident
      present = Map.member (Resource k ident) inventory
      protected = k == Inbound && uses refs ident
      forget = publish writer ledger ledger.state {ids = Map.delete key ledger.state.ids}
  case Kernel.decide owned present False False True protected of
    Keep | owned && not present -> forget
    Blocked -> fail (label key ++ " is referenced by a LiveKit dispatch rule")
    Remove -> do
      owns writer ledger
      modifyIORef' writes (+ 1)
      Api.remove api k ident
      forget
    _ -> fail ("Ownership changed for " ++ label key)

reconcile :: Settings -> Api.Api -> Groups Object -> IORef Int -> Writer -> IO Int
reconcile settings api desired writes writer = do
  ledger <- readRegistry settings
  forM_ ledger.state.pending $ \intent ->
    fail ("Uncertain create, inspect livekit-sip-ids: " ++ T.unpack intent)
  owns writer ledger
  inventory <- Api.inventory api
  foreignRules <- preflight ledger.state.ids desired inventory
  -- Group order places trunks before their rules, and reverses on removal.
  changed <- foldM (change writer api writes inventory foreignRules) ledger (Map.toAscList desired)
  when settings.prune $ do
    let removed = Map.toDescList (Map.difference changed.state.ids desired)
        (first, inbound) = break ((== Inbound) . kindOf . fst) removed
    remaining <- foldM (retire writer api writes inventory foreignRules) changed first
    unless (null inbound) $ do
      -- Rules may have changed since the snapshot, including our own edits.
      refs <- references . Map.elems =<< Api.list api Dispatch
      -- A protected trunk should not block unrelated removals.
      _ <- foldM (retire writer api writes inventory refs) remaining (sortOn (uses refs . snd) inbound)
      pure ()
  pure (Map.size inventory)

data Outcome = Outcome {runs :: Int, failures :: Int, attempts :: Int, lastSuccess :: Integer}

report :: Settings -> Outcome -> Double -> Int -> Bool -> IO ()
report settings stats elapsed count failed = forM_ settings.metrics $ \file -> do
  cpu <- getCPUTime
  let row name value = "idr_livekit_sip_resources_" ++ name ++ "{controller=\"" ++ settings.controller ++ "\"} " ++ show value
      lines' =
        [ row "reconciliations_total" stats.runs,
          row "failures_total" stats.failures,
          row "writes_total" stats.attempts,
          row "duration_seconds" elapsed,
          row "observed" count,
          row "failed" (fromEnum failed),
          row "last_success_timestamp_seconds" stats.lastSuccess,
          row "cpu_seconds_total" (fromIntegral cpu / 1e12 :: Double)
        ]
  target <- privateFile file
  write Atomic (Just 0o644) target (BS.pack (unlines lines'))

main :: IO ()
main = do
  [path] <- getArgs
  settings <- either fail pure =<< eitherDecodeFileStrict' path
  raw <- decodeFileStrict' settings.desired
  bodies <- maybe (fail "Invalid prepared SIP resources") pure (raw >>= parseMaybe groups)
  let desired = Map.mapWithKey (content . kindOf) bodies
  api <- Api.connect settings.url
  let loop totals previous =
        begin settings >>= \case
          Nothing -> do
            when (isJust previous) $ do
              reported <- trySync (report settings totals 0 0 False)
              either (logLine . describe) pure reported
            threadDelay 2000000
            loop totals Nothing
          Just writer -> do
            writes <- newIORef 0
            start <- getMonotonicTime
            result <- trySync (reconcile settings api desired writes writer)
            elapsed <- subtract start <$> getMonotonicTime
            attempted <- readIORef writes
            now <- floor <$> getPOSIXTime
            let (failed, count, message) = case result of
                  Left err -> (True, 0, describe err)
                  Right observed -> (False, observed, "LiveKit SIP resources reconciled")
                stats =
                  Outcome
                    (totals.runs + 1)
                    (totals.failures + fromEnum failed)
                    (totals.attempts + attempted)
                    (if failed then totals.lastSuccess else now)
            when (previous /= Just message || attempted > 0) $
              logLine (message ++ ", writes=" ++ show attempted ++ ", elapsed=" ++ show elapsed)
            reported <- trySync (report settings stats elapsed count failed)
            either (logLine . describe) pure reported
            let seconds = if failed then min 15 settings.interval else settings.interval
            threadDelay (seconds * 1000000)
            loop stats (Just message)
  loop (Outcome 0 0 0 0) Nothing
