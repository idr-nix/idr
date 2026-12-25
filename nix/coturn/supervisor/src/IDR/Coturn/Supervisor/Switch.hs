-- As root in the gateway's network namespace: sends new flows to the gateway's
-- listening ports to the generation that the supervisor names in its
-- runtime directory's switch. Flows that conntrack knows keep their
-- generation, and UDP clients that a live generation answered return to it,
-- so that a live allocation never moves. Flows of slots that no longer live
-- end, so that their next packets start anew at the current generation.
-- Writes what it applied to its own runtime directory.
module IDR.Coturn.Supervisor.Switch
  ( switch,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, bracketOnError)
import Control.Monad (forM_, unless, void)
import Data.Aeson (FromJSON (..), object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.List (nub)
import Data.Maybe (catMaybes, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (logLine, trySync)
import IDR.Coturn.Supervisor.Base
import IDR.Coturn.Supervisor.Network (listenerAddresses)
import IDR.Coturn.Supervisor.Settings
import IDR.Sip.Network (bracket', deviceAddresses, ipv4, ipv6, meshDevice, publishDevice)
import IDR.Sip.Stored (Stored (..), cached, store, unwrap)
import System.Environment (getEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose)
import System.Posix.Files (getFdStatus, isRegularFile)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags, fdToHandle, openFd)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)

-- The supervisor's request: the current slot, the slots that live with the
-- first port of their slots, and the request's ID.
data Wanted = Wanted {current :: Slot, live :: [(Slot, Int)], request :: Integer}

instance FromJSON Wanted where
  parseJSON = withObject "switch" $ \o -> do
    entries <- o .: "live"
    live' <- mapM (withObject "slot" (\entry -> (,) <$> entry .: "slot" <*> entry .: "base")) entries
    Wanted <$> o .: "current" <*> pure live' <*> o .: "id"

-- The gateway's user writes the request: read once, without following a link
-- or waiting on a pipe, and small.
wanted :: FilePath -> IO (Maybe Wanted)
wanted file = do
  read' <- timeout 2000000 (trySync (bracket open hClose (`BS.hGet` 8193)))
  pure $ case read' of
    Just (Right content) | not (BS.null content), BS.length content <= 8192, Stored found <- unwrap content -> Just found
    _ -> Nothing
  where
    open = bracketOnError (openFd file ReadOnly defaultFileFlags {nofollow = True, nonBlock = True, cloexec = True}) closeFd $ \descriptor -> do
      status <- getFdStatus descriptor
      unless (isRegularFile status) $ fail (file ++ " is no regular file")
      fdToHandle descriptor

-- What the switch applied last: the request, its rules, and the slots that
-- lived then, whose flows end once they no longer do.
data Done = Done {doneRequest :: Integer, doneRules :: Text, doneLive :: [(Slot, Int)]}

-- The live slots that the switch applied last, from its own runtime
-- directory, which its restarts keep.
newtype AppliedLive = AppliedLive [(Slot, Int)]

instance FromJSON AppliedLive where
  parseJSON = withObject "applied" $ \o -> do
    entries <- o .: "live"
    AppliedLive <$> mapM (withObject "slot" (\entry -> (,) <$> entry .: "slot" <*> entry .: "base")) entries

switch :: FilePath -> FilePath -> IO ()
switch from supervisor = do
  own <- getEnv "RUNTIME_DIRECTORY"
  -- The addresses every five seconds, and for each new request.
  let addressesOf gateway = (,) <$> (if inMesh gateway then ipv6 <$> deviceAddresses meshDevice else pure Nothing) <*> (if public gateway || not (inMesh gateway) then deviceAddresses publishDevice else pure [])
      loop :: Maybe Done -> (Maybe Text, [Text]) -> Int -> IO ()
      loop done known tick = do
        gateway <- settings from
        asked <- wanted (supervisor </> "switch")
        let fresh = tick `mod` 20 == 0 || fmap request asked /= fmap doneRequest done
        (meshes, link) <- if fresh then addressesOf gateway else pure known
        let ready = if inMesh gateway then isJust meshes else not (null link)
        next <- case asked of
          Just found | ready -> do
            let before = maybe [] doneLive done
                rules = nftRules gateway found (map fst before) (listenerAddresses gateway meshes (catMaybes [ipv4 link, ipv6 link]))
            -- Applied again when the request or the addresses change.
            if Just (request found, rules) == fmap (\d -> (doneRequest d, doneRules d)) done
              then pure done
              else do
                applied <- apply gateway found before rules
                if applied
                  then do
                    store (own </> "applied") (object ["current" .= current found, "live" .= [object ["slot" .= of', "base" .= base] | (of', base) <- live found], "id" .= request found])
                    pure (Just (Done (request found) rules (live found)))
                  else pure done
          _ -> pure done
        threadDelay 250000
        loop next (meshes, link) (tick + 1)
  -- After a restart, the slots that lived before it, so that those that went
  -- meanwhile end too; the rules apply again.
  previous <- cached (own </> "applied")
  loop (fmap (\(AppliedLive found) -> Done 0 "" found) previous) (Nothing, []) 0

shown :: (Show a) => a -> Text
shown = T.pack . show

-- The kinds of pins: a generation's successful answers to a client's STUN
-- Allocate and Refresh, by their message type at the start of the UDP
-- payload, which only a client with credentials gets; and DTLS application
-- data, by its content type, as DTLS hides the messages, which anyone who
-- completes a handshake gets. Each kind has sets of its own, so that DTLS
-- cannot fill those of STUN. Other answers, as to Binding requests, pin
-- nothing. coturn takes both on both UDP ports.
data Pin = Stun | Dtls deriving (Eq, Enum, Bounded)

pinMatch :: Pin -> Text
pinMatch Stun = "@th,64,16 { 0x0103, 0x0104 }"
pinMatch Dtls = "@th,64,8 23"

pinSize :: Pin -> Int
pinSize Stun = 262144
pinSize Dtls = 65536

-- The namespace's rules for the gateway, in one table whose chains are
-- replaced. Pins keep a client's address and port at the generation that
-- holds its allocation, for longer than an allocation may go without a
-- refresh: a client without an allocation starts at the current generation,
-- and one with an allocation returns to its generation, also after a silence
-- that outlasts its conntrack entry. A slot's pins go with its generation.
-- What a generation sends first, as after such a silence, leaves from the
-- public port, so that the client's answer finds its way back.
nftRules :: Gateway -> Wanted -> [Slot] -> [Text] -> Text
nftRules gateway to before addresses =
  T.unlines $
    ["table inet idr-coturn {"]
      ++ [ "  set " <> pins pin l3 of' <> " { type " <> address l3 <> " . inet_service . " <> address l3 <> "; flags dynamic, timeout; size " <> shown (pinSize pin) <> "; }"
         | of' <- slots',
           pin <- [minBound .. maxBound],
           l3 <- ["ip", "ip6"]
         ]
      ++ [ "  chain output { type filter hook output priority filter; policy accept; }",
           "  chain prerouting { type nat hook prerouting priority dstnat; policy accept; }",
           "  chain postrouting { type nat hook postrouting priority srcnat; policy accept; }",
           "}",
           "flush chain inet idr-coturn output",
           "flush chain inet idr-coturn prerouting",
           "flush chain inet idr-coturn postrouting"
         ]
      ++ ["flush set inet idr-coturn " <> pins pin l3 of' | of' <- slots', of' `notElem` map fst (live to), pin <- [minBound .. maxBound], l3 <- ["ip", "ip6"]]
      ++ ["table inet idr-coturn {", "  chain output {"]
      ++ [ "    meta nfproto " <> nfproto l3 <> " udp sport " <> shown (slotPort base of' kind) <> " " <> pinMatch pin <> " update @" <> pins pin l3 of' <> " { " <> l3 <> " daddr . udp dport . " <> l3 <> " saddr timeout " <> shown lifetime <> "s }"
         | (of', base) <- live to,
           (_, kind) <- udpListeners,
           pin <- [minBound .. maxBound],
           l3 <- ["ip", "ip6"]
         ]
      ++ ["  }", "  chain prerouting {"]
      ++ [ "    " <> family at' <> " daddr " <> at' <> " udp dport " <> shown port <> " " <> family at' <> " saddr . udp sport . " <> family at' <> " daddr @" <> pins pin (family at') of' <> " dnat " <> family at' <> " to " <> bracket' at' <> ":" <> shown (slotPort base of' kind)
         | at' <- addresses,
           (port, kind) <- udpListeners,
           (of', base) <- live to,
           of' /= current to,
           pin <- [minBound .. maxBound]
         ]
      ++ [ "    " <> family at' <> " daddr " <> at' <> " " <> proto <> " dport " <> shown port <> " dnat " <> family at' <> " to " <> bracket' at' <> ":" <> shown (slotPort currentBase (current to) kind)
         | at' <- addresses,
           (proto, Just port, kind) <-
             [ ("udp", udp (listeners gateway), Listening),
               ("tcp", tcp (listeners gateway), Listening),
               ("tcp", tls (listeners gateway), TlsListening),
               ("udp", dtls (listeners gateway), TlsListening)
             ]
         ]
      ++ ["  }", "  chain postrouting {"]
      ++ [ "    " <> family at' <> " saddr " <> at' <> " udp sport " <> shown (slotPort base of' kind) <> " snat " <> family at' <> " to " <> bracket' at' <> ":" <> shown port
         | at' <- addresses,
           (port, kind) <- udpListeners,
           (of', base) <- live to
         ]
      ++ ["  }", "}"]
  where
    -- Also those of generations beyond a smaller number of slots, and of
    -- those that lived before, whose sets are emptied.
    slots' = nub (slotsOf gateway ++ map fst (live to) ++ before)
    currentBase = maybe (slotPorts gateway) id (lookup (current to) (live to))
    -- Longer than an allocation may go without a refresh, also one of a
    -- generation that started with coturn's default limit of an hour.
    lifetime = max 3600 (maxLifetime gateway) + 60
    pins pin l3 of' = (if pin == Stun then "pins-" else "dtls-pins-") <> l3 <> "-" <> shown of'
    address l3 = if l3 == "ip" then "ipv4_addr" else "ipv6_addr" :: Text
    nfproto l3 = if l3 == "ip" then "ipv4" else "ipv6" :: Text
    udpListeners = [(port, kind) | (Just port, kind) <- [(udp (listeners gateway), Listening), (dtls (listeners gateway), TlsListening)]]
    family at' = if T.any (== ':') at' then "ip6" else "ip" :: Text

-- Applies the rules, then ends the flows of the slots that no longer live,
-- with the ports that they had, and of the gateway's other slots: a stopped
-- generation's clients start anew at the current one.
apply :: Gateway -> Wanted -> [(Slot, Int)] -> Text -> IO Bool
apply gateway to before rules = do
  (status, _, failure) <- readProcessWithExitCode "nft" ["-f", "-"] (T.unpack rules)
  if status /= ExitSuccess
    then logLine ("the switch did not apply: " ++ trim failure) >> pure False
    else do
      -- Never a port that a live generation has, which a slot at another
      -- first port may share.
      let gone = nub (filter (`notElem` live to) (before ++ [(of', slotPorts gateway) | of' <- slotsOf gateway, of' `notElem` map fst (live to)]))
          kept = [slotPort base of' kind | (of', base) <- live to, kind <- [Listening, TlsListening]]
          ended = nub [port | (of', base) <- gone, kind <- [Listening, TlsListening], let port = slotPort base of' kind, port `notElem` kept]
      forM_ ended $ \port ->
        forM_ ["ipv4", "ipv6"] $ \version -> forM_ ["--reply-port-src", "--orig-port-src"] $ \side ->
          void (trySync (readProcessWithExitCode "conntrack" ["-D", "-f", version, "-p", "udp", side, show port] ""))
      pure True
