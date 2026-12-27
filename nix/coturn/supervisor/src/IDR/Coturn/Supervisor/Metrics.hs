-- coturn's Prometheus exporter, which each generation runs on its slot's
-- port on the workload's loopback: its allocations, and its metrics for the
-- gateway's file, labelled with the generation's slot and state.
module IDR.Coturn.Supervisor.Metrics
  ( Exporter,
    newExporter,
    scrape,
    allocations,
    healthy,
    Family,
    families,
    labelled,
    renderFamilies,
  )
where

import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import IDR.Common.Log (trySync)
import Network.HTTP.Client
import Network.HTTP.Types.Status (statusCode)
import Text.Read (readMaybe)

newtype Exporter = Exporter Manager

newExporter :: IO Exporter
newExporter = Exporter <$> newManager (managerSetProxy noProxy defaultManagerSettings) {managerResponseTimeout = responseTimeoutMicro 2000000}

-- An answer of the exporter at a path, when it gives one with 200.
fetch :: Exporter -> Int -> Text -> IO (Maybe Text)
fetch (Exporter manager) port path = do
  answered <- trySync $ do
    asked <- parseRequest ("http://127.0.0.1:" ++ show port ++ T.unpack path)
    httpLbs asked {requestHeaders = [("Connection", "close")], redirectCount = 0} manager
  pure $ case answered of
    Right response | statusCode (responseStatus response) == 200 -> Just (TE.decodeUtf8With lenientDecode (BL.toStrict (responseBody response)))
    _ -> Nothing

scrape :: Exporter -> Int -> Text -> IO (Maybe Text)
scrape = fetch

-- Whether the exporter answers its health check.
healthy :: Exporter -> Int -> IO Bool
healthy exporter port = (/= Nothing) <$> fetch exporter port "/"

-- A generation's allocations, of every type, from its metrics.
allocations :: Text -> Maybe Integer
allocations text = case mapMaybe sample (T.lines text) of
  -- coturn adds a sample of a type at its first allocation.
  [] | any (T.isPrefixOf "# TYPE turn_total_allocations ") (T.lines text) -> Just 0
  [] -> Nothing
  found -> Just (sum found)
  where
    sample line
      | "turn_total_allocations" `T.isPrefixOf` line,
        (name, rest) <- T.break (`elem` ['{', ' ']) line,
        name == "turn_total_allocations" =
          readMaybe . takeWhile (/= '.') . T.unpack . T.strip . T.takeWhileEnd (/= ' ') $ rest
      | otherwise = Nothing

-- A metric family: its HELP and TYPE lines, and its samples.
data Family = Family {header :: [Text], samples :: [Text]}

-- The families of an exposition, by name, in their order.
families :: Text -> [(Text, Family)]
families text = [(name, family {samples = reverse (samples family)}) | (name, family) <- reverse (foldl' step [] (T.lines text))]
  where
    step found line
      | Just (name, _) <- comment line = add name (Family [line] []) found
      | T.null (T.strip line) || "#" `T.isPrefixOf` line = found
      | otherwise = add (familyOf found (sampleName line)) (Family [] [line]) found
    comment line = case T.words line of
      "#" : kind : name : rest | kind `elem` ["HELP", "TYPE"] -> Just (name, rest)
      _ -> Nothing
    sampleName = T.takeWhile (`notElem` ['{', ' '])
    -- A histogram's or summary's samples belong to its family.
    familyOf found name = case [family | (family, _) <- found, family == name || any (\suffix -> family <> suffix == name) ["_bucket", "_sum", "_count", "_total"]] of
      family : _ -> family
      [] -> name
    add name family found = case lookup name found of
      Just _ -> [(key, if key == name then merge existing family else existing) | (key, existing) <- found]
      Nothing -> (name, family) : found
    -- The samples in reverse: appending each to many would be quadratic.
    merge (Family h s) (Family h' s') = Family (h ++ filter (`notElem` h) h') (s' ++ s)

-- Samples with further labels.
labelled :: [(Text, Text)] -> Family -> Family
labelled labels family = family {samples = map relabel (samples family)}
  where
    extra = T.intercalate "," [key <> "=\"" <> value <> "\"" | (key, value) <- labels]
    relabel line = case T.breakOn "{" line of
      (name, rest)
        | not (T.null rest), not (T.any (== ' ') name) -> name <> "{" <> extra <> (if "{}" `T.isPrefixOf` rest then T.drop 1 rest else "," <> T.drop 1 rest)
      _ -> let (name, rest) = T.break (== ' ') line in name <> "{" <> extra <> "}" <> rest

-- Families of several expositions as one, each family's header once.
renderFamilies :: [[(Text, Family)]] -> Text
renderFamilies expositions = T.unlines (concatMap (\name -> let Family h s = merged Map.! name in h ++ s) order)
  where
    order = foldl' (\seen (name, _) -> if name `elem` seen then seen else seen ++ [name]) [] (concat expositions)
    merged = Map.fromListWith (\new old -> Family (header old ++ filter (`notElem` header old) (header new)) (samples old ++ samples new)) (concat expositions)
