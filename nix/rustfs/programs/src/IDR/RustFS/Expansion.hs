-- A pool that joins a running cluster, taken up without a restart: RustFS
-- closes its topology for the change, checks that every member of the new
-- topology is ready, and has all of them take it at once. The member that
-- holds the lease asks for each step, from what the members say at that
-- moment, so that another member goes on where this one stopped, and
-- records the pool's stage as the cluster takes it up.
module IDR.RustFS.Expansion
  ( Context (..),
    expand,
    rebalance,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.IORef (IORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (logLine)
import IDR.Common.MeshValue (Revision)
import IDR.RustFS.Declaration
import IDR.RustFS.Http
import IDR.RustFS.Kernel.Types qualified as K
import IDR.RustFS.Placement (propose)
import IDR.RustFS.Registry
import MAlonzo.Code.IDR.RustFS.Foreign qualified as Kernel
import System.Clock (Clock (Monotonic), getTime, sec)

data Context = Context
  { declaration :: Declaration,
    api :: Api,
    -- The mesh's directory of the workload, where root proposes.
    directory :: FilePath,
    -- When the last attempt to take a pool up was given up, by the
    -- monotonic clock.
    gaveUp :: IORef (Maybe Integer),
    -- Logs what a pass can repeat for long.
    say :: String -> IO ()
  }

-- What a member says of the cluster's topology.
data Topology = Topology {closed :: Bool, waiting :: Bool, serves :: [Text], lastError :: Maybe Text}

instance FromJSON Topology where
  parseJSON = withObject "pool maintenance status" $ \o ->
    Topology <$> o .: "active" <*> (isJust <$> (o .:? "pendingCommit" :: Parser (Maybe Value))) <*> o .: "activeVolumes" <*> o .:? "lastError"

local :: Declaration -> Text
local d = "[::1]:" <> T.pack (show d.port)

admin :: (FromJSON a) => Context -> Int -> Text -> Text -> Maybe Value -> IO (Either String a)
admin c seconds authority' path payload =
  requestJson c.api seconds (if isJust payload then "POST" else "GET") authority' ("/rustfs/admin/v3/" <> TE.encodeUtf8 path) [] payload

topology :: Context -> Text -> IO (Either String Topology)
topology c authority' = admin c 10 authority' "pools/maintenance/status" Nothing

-- Every member, of the new pool too, serves the pools and has the change
-- behind it. Asking a member also has it take up what it missed of the end
-- of the change.
served :: Context -> Registry -> [Text] -> IO Bool
served c r target = and <$> mapM one (map fst (places r))
  where
    one l = do
      answer <- topology c (authority c.declaration l)
      case answer of
        Right t | not t.closed && not t.waiting && t.serves == target -> (.ready) <$> health c.api.manager (authority c.declaration l)
        _ -> pure False

-- Whether every member of the pools that serve does. A pool is not taken up
-- and no rebalance begun while one restarts, as by its turn of a
-- deployment: RustFS would wait for that member with the writes held, or
-- give the rebalance up.
everyone :: Context -> Registry -> IO Bool
everyone c r = all (.ready) <$> mapM (health c.api.manager . authority c.declaration . fst) (serving r)

-- One step for the pool on its way in. `revision` is that of the pools as
-- read, which a change of them names.
expand :: Context -> Maybe Revision -> Registry -> Int -> Pool -> IO ()
expand c revision r number pool = attempt True
  where
    -- `first`: the pass's first step. After the members were asked to take
    -- the pool up, the next step follows at once: until the stage tells it,
    -- a member that restarts starts without the pool that it has taken.
    attempt first = do
      now <- toInteger . sec <$> getTime Monotonic
      rested <- maybe True (\at -> now - at >= 30) <$> readIORef c.gaveUp
      own <- topology c (local c.declaration)
      case own of
        Left err -> logLine ("This member does not tell the cluster's topology: " <> err)
        Right t -> do
          let taken = t.serves == target
          everywhere <- if taken then served c r target else pure False
          let go asked = case Kernel.step stage t.closed t.waiting asked taken everywhere of
                K.Enter -> when rested $ do
                  up <- and <$> mapM (alive c.api.manager . authority c.declaration) joiners
                  if
                    | not (all isJust pool.members) -> c.say ("Pool " <> show number <> " waits for a member for its empty place")
                    | not up -> c.say ("Pool " <> show number <> " waits for its members to start")
                    | otherwise -> do
                        sound <- everyone c r
                        if sound
                          then change "closes the topology" (admin c 60 (local c.declaration) "pools/maintenance/enter" (Just (object ["mode" .= mode, "reason" .= ("pool " <> show number <> " joins")])) :: IO (Either String Value))
                          else c.say ("Pool " <> show number <> " waits until every member of the cluster serves")
                K.Check -> do
                  -- A member of the pool is ready a moment after it answers,
                  -- and a member that restarts is back after another: the
                  -- check is repeated for that long before the change is given
                  -- up.
                  let ask tries = do
                        sound <- everyone c r
                        answer <- if sound then admin c 120 (local c.declaration) "pools/preflight" (Just (object ["mode" .= mode, "volumes" .= target])) else pure (Left "a member of the cluster does not serve")
                        case answer >>= parseEither report of
                          Right (True, _) -> go (Just True)
                          _ | tries > 0 -> threadDelay 3000000 >> ask (tries - 1)
                          Right (False, reasons) -> c.say ("Pool " <> show number <> " is not ready to join: " <> unwords (map T.unpack reasons)) >> go (Just False)
                          Left err -> c.say ("Pool " <> show number <> " could not be checked: " <> err) >> go (Just False)
                  ask (4 :: Int)
                K.Apply -> do
                  ok <- c.api.mayWrite
                  when ok $ do
                    logLine ("The cluster takes up pool " <> show number)
                    answer <- admin c 900 (local c.declaration) "pools/maintenance/exit" (Just (object ["apply" .= True, "mode" .= mode, "volumes" .= target]))
                    case answer >>= parseEither (withObject "pool reload" (.: "maintenanceExited")) of
                      Right True -> logLine ("Every member took up pool " <> show number)
                      Right False -> logLine ("Some members have yet to take up pool " <> show number)
                      Left err -> logLine ("Pool " <> show number <> " was not taken up: " <> err <> maybe "" ((" (" <>) . (<> ")") . T.unpack) t.lastError)
                    when first (attempt False)
                K.Abort -> do
                  change "opens the topology again" (admin c 60 (local c.declaration) "pools/maintenance/exit" (Just (object ["apply" .= False])) :: IO (Either String Value))
                  writeIORef c.gaveUp (Just now)
                K.Commit -> advance Committing
                K.Finish -> advance Active
                K.Wait -> c.say ("Pool " <> show number <> " waits until every member has taken it up")
          go Nothing
    d = c.declaration
    mode = "expand" :: Text
    stage = if pool.state == Joining then K.Joining else K.Committing
    target = volumes d r (length r.pools)
    joiners = [label number i | (i, Just _) <- zip [1 ..] pool.members]
    report = withObject "pool preflight" $ \o -> (,) <$> o .: "ready" <*> o .: "errors"
    -- A step that RustFS refuses is not tried again at once.
    change what act = do
      ok <- c.api.mayWrite
      when ok $
        act >>= \case
          Right _ -> pure ()
          Left err -> do
            c.say ("RustFS refuses the step that " <> what <> ": " <> err)
            getTime Monotonic >>= writeIORef c.gaveUp . Just . toInteger . sec
    -- A member that restarts starts with the pools that the stage tells:
    -- with the new one only once the cluster has begun to take it up.
    advance next = do
      known <-
        if next == Active && maybe False (.rebalance) d.cluster
          then fmap (Just . Due number . fmap (.run)) <$> moving c
          else pure (Right r.due)
      ok <- c.api.mayWrite
      when ok $ case known of
        Left err -> logLine ("This member does not tell the rebalance: " <> err)
        Right due -> do
          logLine ("Pool " <> show number <> " is " <> (if next == Active then "serving" else "committing"))
          let moved = [if k == number then Pool p.members next else p | (k, p) <- zip [1 ..] r.pools]
          propose c.directory revision r {pools = moved, due}

-- What a member says of the last rebalance.
data Moving = Moving {run :: Text, running :: Bool, failed :: [Text]}

instance FromJSON Moving where
  parseJSON = withObject "rebalance status" $ \o -> do
    statuses <- o .:? "pools" .!= []
    parsed <- mapM (withObject "pool" (\p -> (,,) <$> p .:? "status" .!= ("" :: Text) <*> p .:? "stopping" .!= False <*> p .:? "lastError" .!= "")) statuses
    run <- o .: "id"
    pure
      Moving
        { run,
          running = or [status == "Started" || stopping | (status, stopping, _) <- parsed],
          -- RustFS stops the pools of a rebalance that it could not begin
          -- on every member.
          failed = [T.strip (status <> " " <> err) | (status, _, err) <- parsed, status `elem` ["Failed", "Stopped"]]
        }

-- The last rebalance, if RustFS ever began one.
moving :: Context -> IO (Either String (Maybe Moving))
moving c = do
  answer <- admin c 30 (local c.declaration) "rebalance/status" Nothing
  pure $ case answer of
    Left err | "status 404" `T.isPrefixOf` T.pack err -> Right Nothing
    other -> Just <$> other

-- Has the existing objects spread to the pool that joined, once, and then
-- records it as done. Returns what RustFS reports of a failure.
rebalance :: Context -> Maybe Revision -> Registry -> Due -> IO (Maybe String)
rebalance c revision r wanted
  | not (maybe False (.rebalance) c.declaration.cluster) = Nothing <$ done
  | otherwise =
      moving c >>= \case
        Left err -> Nothing <$ logLine ("This member does not tell the rebalance: " <> err)
        Right (Just m)
          | Just m.run /= wanted.earlier ->
              if
                | m.running -> pure Nothing
                | not (null m.failed) -> pure (Just (unwords (map T.unpack m.failed)))
                | otherwise -> Nothing <$ (logLine ("The objects are spread to pool " <> show wanted.pool) >> done)
        Right _ -> do
          sound <- everyone c r
          ok <- if sound then c.api.mayWrite else pure False
          when ok $ do
            logLine ("Spreading the objects to pool " <> show wanted.pool)
            started <- admin c 120 (local c.declaration) "rebalance/start" (Just (object [])) :: IO (Either String Value)
            either (\err -> unless ("already" `T.isInfixOf` T.pack err) (logLine ("RustFS does not start the rebalance: " <> err))) (const (pure ())) started
          pure Nothing
  where
    done = do
      ok <- c.api.mayWrite
      when ok $ propose c.directory revision r {due = Nothing}
