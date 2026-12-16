{-# LANGUAGE OverloadedStrings #-}

-- Capability proofs for the drain controller, from the live worker. Exit 0
-- prints the label value, 1 means not capable, 75 cannot tell yet.
module IDR.Worker.Check (capability) where

import Control.Monad (unless)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B
import Data.Set qualified as Set
import Data.Text qualified as T
import IDR.Common.File (optionalFile)
import IDR.Worker.Runtime
import IDR.Worker.Settings
import IDR.Worker.Slots (usedSlots)
import IDR.Worker.Views (slotDirectory)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError)

capability :: Settings -> String -> IO ()
capability s kind = do
  present <- optionalFile (readIds s)
  described <- readDescription s
  case (present, described) of
    (Just reserved, Just d) ->
      let ids = running reserved d
       in case kind of
            "isolation" -> answer (T.unpack (isolation s))
            "user-namespaces" -> userNamespaces ids d
            _ -> refuse ("unknown capability " ++ kind)
    _ -> wait "the worker runtime is not running yet"
  where
    answer value = putStrLn value >> exitWith ExitSuccess
    refuse why = hPutStrLn stderr why >> exitWith (ExitFailure 1)
    wait why = hPutStrLn stderr why >> exitWith (ExitFailure 75)
    userNamespaces ids d = do
      live' <- maybe (pure (not (userNamespace ids))) alive (live d)
      unless live' $ wait "the worker init is not running"
      unless (pods d <= exposed d && exposed d <= reservedSlots ids && pods d <= configured ids) $
        refuse "maxPods exceeds the exposed or reserved slots"
      subuid <- BS.readFile (runtimeDir s </> "subuid")
      let expected = "kubelet:" <> showB (kubeletFirst ids) <> ":" <> showB (exposed d * 65536) <> "\n"
      unless (subuid == expected) $ refuse "kubelet's subordinate IDs differ from the exposed slots"
      -- Kubelet reads its ranges once, when it starts. Its own records show
      -- whether it allocated from them.
      used <- usedSlots s ids `catchIOError` (refuse . ("kubelet's Pod mappings: " ++) . show)
      unless (used <= exposed d) $ refuse "a Pod mapping that kubelet recorded lies outside the exposed slots"
      if userNamespace ids
        then do
          let root = "/proc" </> show (maybe 0 initPid (live d)) </> "root"
          table <- B.readFile ("/proc" </> show (maybe 0 initPid (live d)) </> "mountinfo")
          let points = Set.fromList [B.unpack (ws !! 4) | l <- B.lines table, let ws = B.words l, length ws > 4]
              missing = [index | index <- [0 .. exposed d - 1], v <- views s, not (Set.member (slotDirectory index </> T.unpack (viewName v)) points)]
          config <- readUntrusted (root ++ "/run/idr-worker/views.json")
          case (missing, config >>= decodeStrict' :: Maybe Value) of
            ([], Just _) -> answer "v1"
            ([], Nothing) -> refuse "the runtime adapter configuration is missing"
            (gaps, _) -> refuse ("slot views missing: " ++ show (take 5 gaps))
        else answer "v1"
    showB n = B.pack (show n)
