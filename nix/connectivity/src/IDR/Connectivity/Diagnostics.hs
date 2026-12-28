{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE NoFieldSelectors #-}

-- Local observations only. The CLI reads the same atomic snapshot as
-- status, without opening connections or waking any discovery workers.
module IDR.Connectivity.Diagnostics
  ( Entry (..),
    note,
    History,
    new,
    observe,
    waiting,
    snapshot,
    family,
    order,
    display,
  )
where

import Control.Exception (bracket_)
import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as B
import Data.ByteString.Lazy.Char8 qualified as L
import Data.Char (isControl)
import Data.Foldable (toList)
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.IO qualified as Text
import GHC.Generics (Generic)
import IDR.Connectivity.Types
import System.Exit (die)

data Entry = Entry
  { component :: Text,
    detail :: Text,
    observedBootSeconds :: Maybe Double,
    retryBootSeconds :: Maybe Double
  }
  deriving (Generic, ToJSON, FromJSON)

note :: Text -> Text -> Entry
note name message = Entry name message Nothing Nothing

family :: Bool -> Text
family v6 = if v6 then "IPv6" else "IPv4"

-- One observation per configured server and protocol or DHT worker.
-- Never store exception text, messages from strangers or credentials.
type History = IORef (Map Text Entry)

new :: IO History
new = newIORef M.empty

observe :: History -> Text -> Text -> Maybe Double -> IO ()
observe history name message retry = do
  now <- bootTime
  atomicModifyIORef' history (\m -> (M.insert name (Entry name message (Just now) retry) m, ()))

forget :: History -> Text -> IO ()
forget history name = atomicModifyIORef' history (\m -> (M.delete name m, ()))

waiting :: History -> Text -> Text -> Double -> IO a -> IO a
waiting history name message at = bracket_ (observe history name message (Just at)) (forget history name)

snapshot :: History -> IO [Entry]
snapshot history = M.elems <$> readIORef history

order :: Config -> [Entry]
order cfg =
  [ note (kind <> " order") (Text.intercalate " > " names)
  | (kind, names) <-
      [ ("STUN", map (.name) cfg.stun),
        ("TURN", map (.name) cfg.turn),
        ("NATS", map (.name) cfg.nats),
        ("DHT bootstrap", [n.name | d <- toList cfg.dht, n <- toList d.bootstrap])
      ],
    not (null names)
  ]

display :: Bool -> B.ByteString -> IO ()
display asJson bytes = do
  let parse o = do
        versioned o
        (,) <$> o .: "reconciliationFailed" <*> o .:? "diagnostics" .!= []
  (failed, entries) <- either die pure (eitherDecodeStrict' bytes >>= parseEither parse)
  now <- bootTime
  let seconds n = Text.pack (show (max 0 (ceiling n :: Int))) <> "s"
      clean = Text.map (\c -> if isControl c then ' ' else c)
      render (Entry name message at due) =
        clean (name <> "  " <> message)
          <> maybe "" (\t -> "  (" <> seconds (now - t) <> " ago)") at
          <> maybe "" (\t -> if t <= now then "  retry due" else "  retry in " <> seconds (t - now)) due
  if asJson
    then L.putStrLn (encode (object ["version" .= (1 :: Int), "nowBootSeconds" .= now, "reconciliationFailed" .= (failed :: Bool), "diagnostics" .= (entries :: [Entry])]))
    else do
      if failed
        then Text.putStrLn "Reconciliation failed. These observations may be stale."
        else
          if null entries then Text.putStrLn "No diagnostics in this snapshot. Check idr-connectivity status." else pure ()
      mapM_ (Text.putStrLn . render) entries
