-- Sends spans to a collector as OTLP/HTTP JSON over a Unix socket. The
-- caller only appends to a bounded queue. The collector can depend on the
-- caller's own work, so it may be away for long: the newest spans stay.
module IDR.Connectivity.Telemetry.Otlp
  ( Span (..),
    Value (..),
    Exporter,
    newExporter,
    enqueue,
    run,
    Loss (..),
    Stats (..),
    stats,
  )
where

import Control.Concurrent (MVar, newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Exception (bracketOnError, fromException)
import Control.Monad (forever, unless, void, when)
import Data.Aeson qualified as Json
import Data.Aeson.Types (Pair, (.=))
import Data.Foldable (toList)
import Data.IORef
import Data.Ix (Ix)
import Data.Sequence (Seq, (|>))
import Data.Sequence qualified as Seq
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Connectivity.Telemetry.Counters
import Network.HTTP.Client
import Network.HTTP.Types.Status (Status, statusCode, statusIsSuccessful)
import Network.Socket qualified as Socket
import System.Timeout (timeout)
import Text.Printf (printf)

data Value = Number Int | Name Text

-- Times are monotonic. They become wall time only when sent, by when a
-- machine that has just booted has more likely set its clock.
data Span = Span
  { trace :: (Word64, Word64),
    ident :: Word64,
    parent :: Maybe Word64,
    name :: Text,
    started :: Double,
    ended :: Double,
    -- Nothing for work that was given up, which neither succeeded nor failed.
    succeeded :: Maybe Bool,
    attributes :: [(Text, Value)]
  }

data Loss = Overflow | Rejected deriving (Show, Eq, Ord, Enum, Bounded, Ix)

data Exporter = Exporter
  { service :: Text,
    manager :: Manager,
    pending :: IORef (Seq Span),
    ready :: MVar (),
    sent :: Table (),
    lost :: Table Loss
  }

newExporter :: Text -> FilePath -> IO Exporter
newExporter service path = do
  manager <- newManager (managerSetProxy noProxy defaultManagerSettings) {managerRawConnection = pure (\_ _ _ -> connect)}
  Exporter service manager <$> newIORef Seq.empty <*> newEmptyMVar <*> newTable <*> newTable
  where
    connect = bracketOnError (Socket.socket Socket.AF_UNIX Socket.Stream 0) Socket.close $ \socket -> do
      Socket.connect socket (Socket.SockAddrUnix path)
      socketConnection socket 8192

enqueue :: Exporter -> Span -> IO ()
enqueue e span' = do
  full <- atomicModifyIORef' e.pending $ \queue ->
    if Seq.length queue >= 4096 then (Seq.drop 1 queue |> span', True) else (queue |> span', False)
  when full $ add e.lost Overflow 1
  void (tryPutMVar e.ready ())

data Stats = Stats {waiting :: Int, exported :: Int, losses :: [(Loss, Int)]}

stats :: Exporter -> IO Stats
stats e = Stats . Seq.length <$> readIORef e.pending <*> (sum . map snd <$> cells e.sent) <*> cells e.lost

-- Sleeps while there is nothing to send.
run :: Exporter -> IO ()
run e = forever $ do
  takeMVar e.ready
  -- Spans of one change follow each other closely.
  threadDelay 2000000
  drain
  where
    drain = do
      batch <- atomicModifyIORef' e.pending $ \queue -> let (first, rest) = Seq.splitAt 512 queue in (rest, first)
      unless (Seq.null batch) $ deliver 5 batch >> drain

    deliver delay batch = do
      result <- trySync (post e batch)
      let count = Seq.length batch
          later reason = do
            when (delay == 5) $ logLine ("Traces wait for the collector: " ++ reason)
            threadDelay (delay * 1000000)
            deliver (min 60 (delay * 2)) batch
      case result of
        Right (Just status)
          | statusIsSuccessful status -> add e.sent () count
          -- The codes that the OTLP specification lets a client retry.
          | statusCode status `elem` [429, 502, 503, 504] -> later ("HTTP " ++ show (statusCode status))
          | otherwise -> do
              logLine ("The collector refused traces: HTTP " ++ show (statusCode status))
              add e.lost Rejected count
        Right Nothing -> later "timeout"
        Left err -> later (brief err)

    -- http-client describes its whole request too, over many lines.
    brief err = case fromException err of
      Just (HttpExceptionRequest _ reason) -> show reason
      _ -> describe err

post :: Exporter -> Seq Span -> IO (Maybe Status)
post e batch = do
  offset <- (-) . realToFrac <$> getPOSIXTime <*> getMonotonicTime
  timeout 5000000 $ do
    answer <- httpNoBody (request offset) e.manager
    pure (responseStatus answer)
  where
    request offset =
      defaultRequest
        { method = "POST",
          host = "localhost",
          path = "/v1/traces",
          requestHeaders = [("Content-Type", "application/json"), ("Connection", "close")],
          requestBody = RequestBodyLBS (Json.encode (body offset))
        }
    body offset =
      Json.object
        [ "resourceSpans"
            .= [ Json.object
                   [ "resource" .= Json.object ["attributes" .= [attribute ("service.name", Name e.service)]],
                     "scopeSpans" .= [Json.object ["spans" .= map (encodeSpan offset) (toList batch)]]
                   ]
               ]
        ]

encodeSpan :: Double -> Span -> Json.Value
encodeSpan offset s =
  Json.object $
    [ "traceId" .= (hex (fst s.trace) <> hex (snd s.trace)),
      "spanId" .= hex s.ident,
      "name" .= s.name,
      "kind" .= (1 :: Int),
      "startTimeUnixNano" .= nanos s.started,
      "endTimeUnixNano" .= nanos s.ended,
      "attributes" .= map attribute s.attributes,
      "status" .= Json.object ["code" .= maybe (0 :: Int) (\ok -> if ok then 1 else 2) s.succeeded]
    ]
      ++ ["parentSpanId" .= hex p | Just p <- [s.parent]]
  where
    nanos t = show (round ((t + offset) * 1e9) :: Integer)
    hex w = T.pack (printf "%016x" w)

attribute :: (Text, Value) -> Json.Value
attribute (key, value) = Json.object ["key" .= key, "value" .= Json.object [encoded]]
  where
    encoded :: Pair
    encoded = case value of
      Number n -> "intValue" .= show n
      Name text -> "stringValue" .= text
