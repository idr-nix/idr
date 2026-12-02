-- As root in the gateway's network namespace: sends new connections, calls and
-- UDP flows to the generation that the supervisor names in its runtime
-- directory's switch, and new ones of applications to a generation that
-- drains there too, moves UDP flows to it, and ends applications'
-- connections with those that drain. Writes what it applied to its own
-- runtime directory.
module IDR.Sip.Supervisor.Switch
  ( switch,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, bracketOnError)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (FromJSON (..), object, withObject, (.:), (.=))
import Data.ByteString qualified as BS
import Data.List (nub)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Log (logLine, trySync)
import IDR.Sip.Network
import IDR.Sip.Stored (Stored (..), store, unwrap)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Config (replicaNetwork)
import IDR.Sip.Supervisor.Gateway
import System.Environment (getEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose)
import System.Posix.Files (getFdStatus, isRegularFile)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags, fdToHandle, openFd)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)

-- The supervisor's request: the current slot, the slots that live, and the
-- request's ID. A number that is no slot's is no request.
data Wanted = Wanted {current :: Slot, live :: [Slot], request :: Integer}

instance FromJSON Wanted where
  parseJSON = withObject "switch" $ \o -> Wanted <$> o .: "current" <*> o .: "live" <*> o .: "id"

-- The gateway's user writes the request: read once, without following a link
-- or waiting on a pipe, and small. One of another version is no request.
wanted :: FilePath -> IO (Maybe Wanted)
wanted file = do
  read' <- timeout 2000000 (trySync (bracket open hClose (`BS.hGet` 4097)))
  pure $ case read' of
    Just (Right content) | not (BS.null content), BS.length content <= 4096, Stored found <- unwrap content -> Just found
    _ -> Nothing
  where
    -- The handle owns the descriptor once it has it.
    open = bracketOnError (openFd file ReadOnly defaultFileFlags {nofollow = True, nonBlock = True, cloexec = True}) closeFd $ \descriptor -> do
      status <- getFdStatus descriptor
      unless (isRegularFile status) $ fail (file ++ " is no regular file")
      fdToHandle descriptor

switch :: FilePath -> FilePath -> IO ()
switch from supervisor = do
  own <- getEnv "RUNTIME_DIRECTORY"
  let loop done = do
        gateway <- settings from
        asked <- wanted (supervisor </> "switch")
        next <- case asked of
          Just found | Just (request found) /= done -> do
            applied <- redirect gateway found
            if applied
              then do
                store (own </> "applied") (object ["current" .= current found, "live" .= live found, "id" .= request found])
                pure (Just (request found))
              else pure done
          _ -> pure done
        threadDelay 500000
        loop next
  loop Nothing

shown :: (Show a) => a -> Text
shown = T.pack . show

-- The NAT rules of the gateway's namespace for a current slot and the live
-- ones.
redirect :: Gateway -> Wanted -> IO Bool
redirect gateway to = do
  meshes <- ipv6 <$> deviceAddresses meshDevice
  link <- if null (privateAddresses gateway) then deviceAddresses publishDevice else pure (privateAddresses gateway)
  case meshes of
    Nothing -> pure False
    Just own -> do
      let port' = slotPort (kamailioPorts gateway)
          now' = port' (current to)
          replicas' = replicaNetwork gateway
          kamailio = shown (port' (Slot 0)) <> "-" <> shown (port' (Slot 0) + 10 * length slots - 1)
          family at' = if T.any (== ':') at' then "ip6" else "ip" :: Text
          rule at' proto from offset extra = extra <> family at' <> " daddr " <> at' <> " " <> proto <> " dport " <> shown (from :: Int) <> " dnat " <> family at' <> " to " <> bracket' at' <> ":" <> shown (now' + offset :: Int)
          links = catMaybes [ipv4 link, ipv6 link]
          others' = filter (/= current to) slots
          gone = filter (`notElem` live to) others'
          -- The gateway's ports, on the mesh and the published link.
          entry =
            [rule own "udp" 5060 0 "", rule own "tcp" 5060 0 ""]
              ++ [rule own "tcp" 5061 1 "" | meshTls (tls gateway)]
              ++ concat
                [ catMaybes
                    [ (\from -> rule at' "udp" from 0 "") <$> udp (listeners gateway),
                      (\from -> rule at' "tcp" from 0 "") <$> tcp (listeners gateway),
                      (\from -> rule at' "tcp" from 1 "") <$> tls' (listeners gateway),
                      (\from -> rule at' "tcp" from 2 "") <$> wss (listeners gateway)
                    ]
                | at' <- links
                ]
          -- Other slots' mesh ports: applications' new UDP requests to one
          -- that drains, which keeps those of other instances of the gateway,
          -- the replies to its requests, and connections, which bring such
          -- replies and requests in its calls; and all to one that is gone.
          others =
            concat
              [ if other `elem` live to
                  then [rule own "udp" (port' other) 0 ("ip6 saddr != " <> replicas' <> " meta l4proto udp @th,64,56 != 0x5349502f322e30 ")]
                  else [rule own "udp" (port' other) 0 "", rule own "tcp" (port' other) 0 "", rule own "tcp" (port' other + 1) 1 ""]
              | other <- others'
              ]
          -- UDP that the current generation sends from its slot port leaves
          -- from the gateway's UDP port, as the gateway advertises it. Late
          -- packets of others leave from their own, and take no flow of the
          -- gateway's port.
          source = case udp (listeners gateway) of
            Nothing -> []
            Just advertised -> [family at' <> " saddr " <> at' <> " udp sport " <> shown now' <> " snat " <> family at' <> " to " <> bracket' at' <> ":" <> shown advertised | at' <- links]
          local = [rule own "udp" 5060 0 "", rule own "tcp" 5060 0 ""] ++ concat [[rule own "udp" (port' other) 0 "", rule own "tcp" (port' other) 0 ""] | other <- gone]
          indent = map ("    " <>)
          rules =
            T.intercalate "\n" $
              [ "table inet idr-sip {}",
                "delete table inet idr-sip",
                "table inet idr-sip {",
                "  chain prerouting {",
                "    type nat hook prerouting priority dstnat; policy accept;"
              ]
                ++ indent (entry ++ others)
                ++ ["  }", "  chain output {", "    type nat hook output priority -100; policy accept;"]
                ++ indent local
                ++ ["  }", "  chain postrouting {", "    type nat hook postrouting priority srcnat; policy accept;"]
                ++ indent source
                ++ [ "  }",
                     -- UDP of this address reaches the gateway's Kamailio
                     -- ports, here and on other machines, from Kamailio's
                     -- own only, which this hook sees before replies get
                     -- theirs back: rtpengine's media ports, on the same
                     -- address, send what anyone sends to a call.
                     "  chain filter-output {",
                     "    type filter hook output priority filter; policy accept;",
                     "    ip6 saddr " <> own <> " ip6 daddr " <> replicas' <> " udp dport { 5060, " <> kamailio <> " } udp sport != " <> kamailio <> " drop",
                     "  }",
                     "}"
                   ]
      (status, _, failure) <- readProcessWithExitCode "nft" ["-f", "-"] (T.unpack rules)
      if status /= ExitSuccess
        then logLine ("the redirection did not apply: " ++ trim failure) >> pure False
        else do
          -- UDP flows to the gateway's ports and to any slot start anew, at
          -- the current one, and those that other slots sent end: on the
          -- published link all but the current one's, which owns the gateway's
          -- UDP port, and on the mesh those of gone slots.
          let ports = nub ([5060] ++ catMaybes [udp (listeners gateway)] ++ map port' slots)
              conntrack arguments = void (readProcessWithExitCode "conntrack" arguments "")
          forM_ (own : links) $ \at' -> do
            let version = if T.any (== ':') at' then "ipv6" else "ipv4"
            forM_ ports $ \from -> conntrack ["-D", "-f", version, "-p", "udp", "--orig-dst", T.unpack at', "--orig-port-dst", show from]
            forM_ (map port' (if at' == own then gone else others')) $ \from -> conntrack ["-D", "-f", version, "-p", "udp", "--orig-src", T.unpack at', "--orig-port-src", show from]
          -- Applications' connections with generations that drain end, so
          -- that the applications' new calls reach the current one; those
          -- of the gateway's other instances stay.
          let draining = concat [[port' other, port' other + 1] | other <- live to, other /= current to]
          unless (null draining) $ do
            let sports = T.unpack (T.intercalate " or " ["sport = :" <> shown from | from <- draining])
            (reset, _, errors') <- readProcessWithExitCode "ss" ["-K", "-tn", "state", "established", "( " ++ sports ++ " )", "and", "src", "[" ++ T.unpack own ++ "]", "and", "not", "dst", "[" ++ T.unpack replicas' ++ "]"] ""
            when (reset /= ExitSuccess) $ logLine ("connections of applications did not end: " ++ trim errors')
          pure True
