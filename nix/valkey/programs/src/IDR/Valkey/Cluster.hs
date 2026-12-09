-- A member of a Valkey Cluster: its node's settings, its place in the
-- cluster when it is a primary without slots, and the return of its shard's
-- preferred primary to that role. Once a member has its place, Valkey's
-- nodes.conf beside the data keeps it.
module IDR.Valkey.Cluster
  ( clusterSettings,
    nodename,
    form,
    forgetReplaced,
    takeBack,
    shardsOf,
    items,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Control.Monad (forM_, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IP (IPv6)
import Data.List (find, nub)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, listToMaybe)
import Data.Text.Encoding qualified as TE
import IDR.Common.Log (describe, logLine)
import IDR.Valkey.Declaration
import IDR.Valkey.Discovery (awaitOwnAddress, otherMembers)
import IDR.Valkey.Kernel.Types qualified as K
import IDR.Valkey.Render
import IDR.Valkey.Resp
import MAlonzo.Code.IDR.Valkey.Foreign (step)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- The node's name in Valkey's log and nodes.conf, which the members read
-- from each other: its shard, and whether it is the shard's preferred
-- primary.
nodename :: Cluster -> ByteString
nodename cl = TE.encodeUtf8 cl.shard <> (if cl.primary then "/primary" else "")

clusterSettings :: Declaration -> Cluster -> IO ByteString
clusterSettings d cl = do
  own <- awaitOwnAddress
  pure $
    BS.concat
      [ line ["cluster-enabled", "yes"],
        line ["cluster-config-file", quote (BC.pack (d.paths.state </> "nodes.conf"))],
        line ["cluster-announce-ip", quote (BC.pack (show own))],
        if isJust cl.initialEpoch then "" else line ["cluster-announce-human-nodename", quote (nodename cl)]
      ]

-- What a member says of itself: its node, its shard, whether it is the
-- shard's preferred primary, the primary that it follows or itself, whether
-- that primary holds slots, and the slots that its view assigns.
data Member = Member
  { node :: ByteString,
    shard :: ByteString,
    preferred :: Bool,
    primary :: ByteString,
    owns :: Bool,
    assigned :: [K.Range]
  }

view :: Connection -> IO Member
view c = do
  node <- maybe (fail "CLUSTER MYID: no node") pure . bulk =<< command_ 5 c ["CLUSTER", "MYID"]
  name <- bulks <$> command_ 5 c ["CONFIG", "GET", "cluster-announce-human-nodename"]
  shards <- shardsOf <$> command_ 5 c ["CLUSTER", "SHARDS"]
  let (slots, nodes) = fromMaybe ([], []) (find (any (\(i, _, _) -> i == node) . snd) shards)
      full = case name of
        [_, n] -> n
        _ -> ""
      (shard, preferred) = maybe (full, False) (,True) (BC.stripSuffix "/primary" full)
  pure
    Member
      { node,
        shard,
        preferred,
        primary = fromMaybe node (listToMaybe [i | (i, "master", health) <- nodes, health /= "fail"]),
        owns = not (null slots),
        assigned = concatMap fst shards
      }

-- CLUSTER SHARDS: each shard's slots, and its nodes with their roles and
-- health.
shardsOf :: Reply -> [([K.Range], [(ByteString, ByteString, ByteString)])]
shardsOf r = [(ranges (lookup "slots" s), nodes (lookup "nodes" s)) | s <- map entries (items r)]
  where
    ranges v = pairs [n | Integer n <- maybe [] items v]
    pairs (a : b : rest) = K.Range a b : pairs rest
    pairs _ = []
    nodes v = [(i, role, fromMaybe "" (text "health" f)) | f <- map entries (maybe [] items v), Just i <- [text "id" f], Just role <- [text "role" f]]
    text k f = lookup k f >>= bulk

items :: Reply -> [Reply]
items (MultiBulk (Just rs)) = rs
items _ = []

entries :: Reply -> [(ByteString, Reply)]
entries = pairs . items
  where
    pairs (Bulk (Just k) : v : rest) = (k, v) : pairs rest
    pairs _ = []

-- The members' view of themselves, as their user idr, where they answer.
heardFrom :: Declaration -> [IPv6] -> IO [(String, Member)]
heardFrom d addresses = do
  passwords <- readPasswords d
  auth <- firstPassword passwords d.members
  catMaybes
    <$> mapM
      (\a -> either (\(_ :: SomeException) -> Nothing) (Just . (show a,)) <$> try (with 2 (Tcp (show a) d.port) (Login "idr" auth) view))
      addresses

-- A primary without slots, such as a new member, takes its place as the
-- kernel's `step` decides from the other members' answers. It meets them
-- only then, so that a member that should replicate never shows as a
-- primary without slots, to which an operator's rebalance would move slots.
form :: Declaration -> Cluster -> Connection -> IO ()
form d cl c = do
  -- Announce the shard only once the local epoch is set. If several
  -- fresh nodes meet at epoch zero, a peer may later reject a replica's
  -- switch to its primary's lower epoch as stale.
  forM_ cl.initialEpoch $ \epoch -> do
    status <- report c ["CLUSTER", "INFO"]
    when (M.lookup "cluster_known_nodes" status == Just "1" && M.lookup "cluster_my_epoch" status == Just "0") $
      void (command_ 5 c ["CLUSTER", "SET-CONFIG-EPOCH", BC.pack (show epoch)])
    void (command_ 5 c ["CONFIG", "SET", "cluster-announce-human-nodename", nodename cl])
  me <- view c
  if me.primary == me.node && not me.owns
    then decide me 60
    else do
      -- After a full renumbering none of nodes.conf's endpoints may
      -- answer. Reconnect to known node IDs at their current addresses.
      known <- nodesOf c
      heard <- otherMembers d >>= heardFrom d
      forM_ heard $ \(ip, member) ->
        when (any (\(i, old, _, _) -> i == member.node && old /= BC.pack ip) known) (meetAt ip)
  where
    meetAt a = void (command_ 10 c ["CLUSTER", "MEET", BC.pack a, BC.pack (show d.port), BC.pack (show cl.busPort)])
    decide :: Member -> Int -> IO ()
    decide me n = do
      others <- otherMembers d
      heard <- filter (not . BS.null . (.shard) . snd) <$> heardFrom d others
      let mine = [m | (_, m) <- heard, m.shard == TE.encodeUtf8 cl.shard, m.primary /= me.node]
          owner = listToMaybe [m.primary | m <- mine, m.owns]
          leader = listToMaybe [m.primary | m <- mine, m.preferred]
          -- Registration is incremental. Check the declared membership even
          -- if every address currently visible to this machine answered.
          members = me : map snd heard
          expected = M.mapKeys TE.encodeUtf8 cl.shards
          required = case d.automatic of
            Nothing -> members
            Just _ -> filter (\m -> M.member m.shard expected) members
          counts = M.fromListWith (+) [(m.shard, 1) | m <- required]
          leaders = M.fromListWith (+) [(m.shard, 1 :: Int) | m <- required, m.preferred]
          complete =
            (isJust d.automatic || length heard == length others)
              && (isJust cl.share || any (.owns) members)
              && length (nub (map (.node) members)) == length members
              && counts == expected
              && leaders == M.map (const 1) counts
          meet = mapM_ (meetAt . fst) heard
      case (step cl.primary (isJust owner) (isJust leader) complete (uncurry K.Range <$> cl.share) (concatMap ((.assigned) . snd) heard), owner, leader) of
        (K.FollowOwner, Just primary, _) -> meet >> follow primary 30
        (K.FollowLeader, _, Just primary) -> meet >> follow primary 30
        (K.Claim, _, _) | Just (first, final) <- cl.share -> do
          meet
          logLine ("Taking the shard's slots " <> show first <> "-" <> show final)
          void (command_ 10 c ["CLUSTER", "ADDSLOTSRANGE", BC.pack (show first), BC.pack (show final)])
        (K.Stay, _, _) -> meet >> logLine "Joining as a primary awaiting slot transfers"
        _
          | n <= 0 -> do
              logLine "No member of the shard to follow yet; starting again"
              exitWith (ExitFailure 1)
          | otherwise -> do
              when (n `mod` 15 == 0) (logLine "Waiting for all declared members to answer, or for the shard's preferred primary")
              threadDelay 2000000
              decide me (n - 1)
    -- The node knows the primary once the cluster's handshake with it ends.
    follow :: ByteString -> Int -> IO ()
    follow primary n =
      command 10 c ["CLUSTER", "REPLICATE", primary] >>= \case
        Error e
          | n > 0 -> threadDelay 1000000 >> follow primary (n - 1)
          | otherwise -> fail ("CLUSTER REPLICATE: " <> BC.unpack e)
        _ -> logLine ("Replicating " <> BC.unpack primary)

-- A member that joined under a new node ID, as after a loss of its data,
-- leaves its former ID in the other members' tables, which they mark
-- `noaddr` once its address answers with another ID: Valkey says that such
-- a node does not come back. Every member forgets those that hold no slots,
-- within the minute in which a forgotten node stays banned from gossip. A
-- member waits for the marks while another ID still has its address.
forgetReplaced :: Declaration -> Connection -> IO ()
forgetReplaced d c = do
  own <- BC.pack . show <$> awaitOwnAddress
  self <- maybe (fail "CLUSTER MYID: no node") pure . bulk =<< command_ 5 c ["CLUSTER", "MYID"]
  others <- otherMembers d
  passwords <- readPasswords d
  auth <- firstPassword passwords d.members
  let targets = map (\a -> Tcp (show a) d.port) others
      tables = catMaybes <$> mapM (\t -> either (\(_ :: SomeException) -> Nothing) Just <$> try (with 2 t (Login "idr" auth) nodesOf)) targets
      poll :: Int -> IO [ByteString]
      poll n = do
        seen <- concat <$> tables
        let former = [i | (i, ip, _, _) <- seen, ip == own, i /= self]
            gone = nub [i | (i, _, flags, slots) <- seen, "noaddr" `elem` flags, "fail" `elem` flags, not slots]
        if not (null former) && n > 0 then threadDelay 2000000 >> poll (n - 1) else pure gone
  gone <- poll 15
  forM_ gone $ \i -> do
    logLine ("Forgetting the node " <> BC.unpack i <> ", whose address another node has")
    forM_ targets $ \t -> try (with 2 t (Login "idr" auth) (\o -> command 5 o ["CLUSTER", "FORGET", i])) :: IO (Either SomeException Reply)
    void (command 5 c ["CLUSTER", "FORGET", i])

-- CLUSTER NODES: each node's ID, IP, flags, and whether it holds slots.
nodesOf :: Connection -> IO [(ByteString, ByteString, [ByteString], Bool)]
nodesOf c = do
  r <- command_ 5 c ["CLUSTER", "NODES"]
  pure [(i, ipOf address, BC.split ',' flags, not (null slots)) | (i : address : flags : _ : _ : _ : _ : _ : slots) <- map BC.words (maybe [] BC.lines (bulk r))]
  where
    -- `<ip>:<port>@<bus port>[,<hostname>]`, with an IPv6 address bare.
    ipOf a = let hostPort = BC.takeWhile (/= '@') a in maybe "" fst (BC.unsnoc (fst (BC.spanEnd (/= ':') hostPort)))

-- The shard's preferred primary, as a replica in sync with a primary of its
-- shard, takes the role back with a coordinated failover, which loses no
-- acknowledged write: the role spreads the primaries over the machines, and
-- a machine with two of them would take the cluster's majority with it. It
-- first waits, for two seconds a poll, for the cluster to be ok, by which
-- time a restarted node has learned of the failover in which it handed its
-- role over.
takeBack :: Declaration -> Cluster -> Connection -> Int -> IO ()
takeBack d cl c polls = try (poll polls) >>= either (\e -> logLine ("Not taking the primary's role back: " <> describe (e :: SomeException))) pure
  where
    poll n = do
      i <- info c ["replication"]
      state <- report c ["CLUSTER", "INFO"]
      let settled = M.lookup "cluster_state" state == Just "ok"
          synced = M.lookup "master_link_status" i == Just "up" && M.lookup "master_sync_in_progress" i /= Just "1"
      case M.lookup "role" i of
        Just "master" | settled -> pure ()
        Just "slave" | settled && synced -> do
          same <- ofShard i
          if same then failover else logLine "Not taking a primary's role back: this member follows another shard's primary"
        role
          | n > 1 -> threadDelay 2000000 >> poll (n - 1)
          | otherwise -> when (role == Just "slave") (logLine "The shard's primary stays another member for now")
    ofShard i = case (M.lookup "master_host" i, M.lookup "master_port" i >>= readMaybe . BC.unpack) of
      (Just host, Just port) -> do
        passwords <- readPasswords d
        auth <- firstPassword passwords d.members
        m <- with 5 (Tcp (BC.unpack host) port) (Login "idr" auth) view
        pure (m.shard == TE.encodeUtf8 cl.shard)
      _ -> pure False
    failover = do
      logLine "Taking the shard's primary role back"
      void (command_ 10 c ["CLUSTER", "FAILOVER"])
      promoted (30 :: Int)
    promoted n = do
      i <- info c ["replication"]
      when (M.lookup "role" i /= Just "master") $
        if n > 0 then threadDelay 1000000 >> promoted (n - 1) else logLine "The failover did not end in time"
