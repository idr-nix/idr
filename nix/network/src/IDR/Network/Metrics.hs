-- The collector sees only its own network devices. Collect the link
-- counters inside the namespaces and the proxy counters from systemd.
module IDR.Network.Metrics (collect) where

import Control.Monad (forM, (>=>))
import Data.List (stripPrefix)
import Data.Map.Strict qualified as M
import Data.Maybe (mapMaybe)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.State (readSaved)
import IDR.Network.Config
import IDR.Network.Kernel
import IDR.Network.Netlink (linkStats)
import Text.Read (readMaybe)
import UnliftIO.Async (pooledForConcurrentlyN)

collect :: Config -> IO [String]
collect cfg = do
  interfaces <- pooledForConcurrentlyN 8 (M.toList cfg.namespaces) $ \(name, ns) -> report $ do
    rows <- linkStats ns
    let managed = map (.nic.device) (M.elems ns.links) ++ [d.nic.device | d <- cfg.devices, d.namespace == name]
    pure
      [ "idr_network_" ++ metric ++ "_total{namespace=" ++ show name.label ++ ",device=" ++ show nic ++ ",direction=" ++ show direction ++ "} " ++ show count
      | (nic, stats) <- rows,
        elem nic managed,
        (metric, rx, tx) <- stats,
        (direction, count) <- [("receive" :: String, rx), ("transmit", tx)]
      ]
  let units = M.toList cfg.proxies
  records <-
    if null units
      then pure []
      else report $ do
        output <- feed (cfg.namespaces M.! Name "root") (["systemctl", "show", "--property=Id,ActiveState,IPIngressBytes,IPEgressBytes", "--"] ++ [unit ++ ".service" | (unit, _) <- units]) ""
        pure (blocks (lines output))
  let byUnit = M.fromList [(unit, row) | row <- records, unit <- mapMaybe (stripPrefix "Id=") row]
  proxies <- forM units $ \(unit, proxy) -> report $ do
    let labels = "{proxy=" ++ show proxy ++ "} "
    properties <- maybe (fail ("Missing proxy " ++ unit)) pure (M.lookup (unit ++ ".service") byUnit)
    sessions <- readSaved 1 ("/run/" ++ unit ++ "/stats.json") :: IO (Maybe (Int, Integer, Integer))
    let traffic property metric =
          [ "idr_network_proxy_" ++ metric ++ "_bytes_total" ++ labels ++ show n
          | n <- mapMaybe (stripPrefix (property ++ "=") >=> readMaybe) properties :: [Integer],
            n < 18446744073709551615
          ]
        active = "ActiveState=active" `elem` properties
    pure $
      ["idr_network_proxy_active" ++ labels ++ (if active then "1" else "0")]
        ++ traffic "IPIngressBytes" "received"
        ++ traffic "IPEgressBytes" "sent"
        ++ case sessions of
          Just (size, packets, drops) ->
            [ "idr_network_proxy_sessions" ++ labels ++ show size,
              "idr_network_proxy_packets_total" ++ labels ++ show packets,
              "idr_network_proxy_drops_total" ++ labels ++ show drops
            ]
          Nothing -> []
  pure (concat (interfaces ++ proxies))
  where
    report action = trySync action >>= either (\err -> [] <$ logLine (describe err)) pure

    blocks [] = []
    blocks rows = let (fields, rest) = break null rows in fields : blocks (drop 1 rest)
