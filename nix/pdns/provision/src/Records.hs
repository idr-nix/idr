module Records (validate, plan) where

import Control.Monad (forM, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Pair, Parser, modifyFailure, parseEither)
import Data.Char (chr, isDigit, isSpace)
import Data.IP (IPv4, IPv6)
import Data.List (partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word16, Word32)
import Text.Read (readMaybe)

type Zone a = Map Text (Map Text a)

data Mode = Observe | Additive | Authoritative deriving (Eq)

data Desired = Retire | Ensure Mode Word32 (Map Text Text) deriving (Eq)

data Current = Current {ttl :: Word32, active :: Set Text, disabled :: Bool}

-- PowerDNS returns compressed addresses and single separators for numeric
-- fields. Preserve spaces and case in quoted data, especially TXT records.
content :: Text -> Text -> Parser Text
content kind raw = do
  let value = T.strip raw
      invalid = fail ("Invalid " <> T.unpack kind <> " content")
      isPriority field = maybe False ((== field) . T.pack . show) (readMaybe @Word16 (T.unpack field))
      target n = case splitAt n (T.words value) of
        (fields, [host])
          | length fields == n,
            "." `T.isSuffixOf` host,
            all isPriority fields ->
              pure (T.unwords (fields ++ [T.toLower host]))
        _ -> invalid
  case kind of
    "A" -> maybe invalid (pure . T.pack . show) (readMaybe @IPv4 (T.unpack value))
    "AAAA" -> maybe invalid (pure . T.pack . show) (readMaybe @IPv6 (T.unpack value))
    "MX" -> target 1
    "SRV" -> target 3
    "TXT"
      | T.length value < 2 || T.head value /= '"' || T.last value /= '"' ->
          fail "TXT values must include double quotes"
    "LUA" -> pure raw
    _
      | kind `elem` ["DS", "CDS", "TLSA", "SMIMEA", "SSHFP", "ZONEMD"] -> pure (T.toLower value)
      | kind `elem` ["CNAME", "NS", "PTR", "DNAME"] -> target 0
      | T.null value -> invalid
      | otherwise -> pure value

-- PowerDNS normalizes separators and decodes printable RFC 1035 escapes
-- when accepting a change. Compare the expected GET form but send the
-- original escapes, or a literal backslash could be decoded twice.
expected :: Text -> Text -> Text
expected "LUA" = id
expected _ = T.pack . chunks False . T.unpack
  where
    chunks _ [] = []
    chunks q ('\\' : a : b : c : xs)
      | all isDigit [a, b, c],
        Just n <- readMaybe [a, b, c],
        n >= 32,
        n < 127 =
          chr n : chunks q xs
    chunks q ('\\' : x : xs) | not (isDigit x) = x : chunks q xs
    chunks q ('"' : xs) = '"' : chunks (not q) xs
    chunks False (x : xs) | isSpace x = ' ' : chunks False (dropWhile isSpace xs)
    chunks q (x : xs) = x : chunks q xs

conflict :: Text -> Text -> Set Text -> Bool
conflict zone name kinds =
  (Set.member "CNAME" kinds && (name == zone || Set.size kinds > 1))
    || (name /= zone && Set.member "NS" kinds && Set.member "DNAME" kinds)

desired :: Text -> Value -> Parser (Zone Desired)
desired zone value = parseJSON value >>= Map.traverseWithKey owner
  where
    owner name fields = do
      requests <- Map.traverseWithKey (request name) fields
      when (conflict zone name (Map.keysSet (Map.filter (/= Retire) requests))) $
        fail ("Conflicting DNS record types at " <> T.unpack name)
      pure requests
    request name kind fields = modifyFailure ((T.unpack (name <> " " <> kind) <> ": ") <>) $ do
      when (kind == "SOA") $ fail "PowerDNS manages the SOA"
      when (kind `elem` ["OPT", "TSIG"]) $ fail "Invalid PowerDNS record type"
      values <- fields .: "records" >>= mapM (content kind)
      mode <- fields .: "mode"
      case mode of
        String "retire" -> do
          when (name == zone && kind == "NS") $ fail "Cannot retire the apex NS set"
          unless (null values) $ fail "Retirement takes no records"
          pure Retire
        _ -> do
          action <- case mode of
            String "observe" -> pure Observe
            String "additive" -> pure Additive
            String "authoritative" -> pure Authoritative
            _ -> fail "Unknown record set mode"
          let unique = Map.fromList [(expected kind v, v) | v <- values]
          when (Map.null unique) $ fail "Empty record set"
          when (kind == "DS" && name == zone) $ fail "DS is not allowed at the apex"
          when (kind == "DNSKEY" && name /= zone) $ fail "DNSKEY is only allowed at the apex"
          when (kind `elem` ["CNAME", "DNAME"] && Map.size unique /= 1) $ fail "Expected a single target"
          Ensure action <$> fields .: "ttl" <*> pure unique

validate :: Text -> Value -> Either String ()
validate zone = parseEither (void . desired zone)

inventory :: Text -> Object -> Parser (Zone Current)
inventory zone doc = do
  actual <- T.toLower <$> doc .: "name"
  unless (actual == zone) $ fail "PowerDNS returned a different zone"
  entries <- doc .: "rrsets" >>= mapM parseSet
  let live = Map.fromListWith Map.union entries
  unless (sum (fmap Map.size live) == length entries) $ fail "Duplicate PowerDNS record set"
  case Map.lookup zone live >>= Map.lookup "SOA" of
    Just soa | not soa.disabled && Set.size soa.active == 1 -> pure live
    _ -> fail "PowerDNS returned an incomplete or disabled zone"
  where
    parseSet fields = do
      name <- T.toLower <$> fields .: "name"
      kind <- T.toUpper <$> fields .: "type"
      ttl <- fields .: "ttl"
      records <- fields .: "records"
      values <- forM records $ \r -> (,) <$> r .: "disabled" <*> (r .: "content" >>= content kind)
      pure (name, Map.singleton kind (Current ttl (Set.fromList [v | (False, v) <- values]) (any fst values)))

plan :: Text -> Value -> Value -> Either String ([Value], [Text])
plan zone declaration reply = do
  requests <- parseEither (desired zone) declaration
  current <- parseEither (withObject "PowerDNS zone" (inventory zone)) reply
  pure $ foldMap (changes current) (Map.toList requests)
  where
    -- EXTEND checks only the selected type. Check the other live types too,
    -- and retire a conflicting old set before introducing its replacement.
    changes current (name, sets)
      | conflict zone name resulting = ([], ["Conflicting record types at " <> name])
      | otherwise = foldMap change (removals ++ additions)
      where
        known = Map.findWithDefault Map.empty name current
        (removals, additions) = partition ((== Retire) . snd) (Map.toList sets)
        remains kind live = live.disabled || (not (Set.null live.active) && Map.lookup kind sets /= Just Retire)
        resulting = Map.keysSet (Map.filterWithKey remains known) <> Set.fromList (map fst additions)
        change (kind, request) = reconcile name kind request (Map.lookup kind known)

reconcile :: Text -> Text -> Desired -> Maybe Current -> ([Value], [Text])
reconcile name kind request actual = case request of
  Retire
    | disabled -> blocked
    | Set.null existing -> mempty
    | otherwise -> ([patch "DELETE" []], [])
  Ensure mode ttl wanted
    | Map.null missing && sameTTL && (mode == Additive || Set.size existing == Map.size wanted) -> mempty
    | mode == Observe -> report "differs from declaration"
    | disabled -> blocked
    | mode == Authoritative -> ([write "REPLACE" ttl (Map.elems wanted)], [])
    | kind `elem` ["CNAME", "DNAME"] && not (Set.null existing || Map.null missing) -> report "already has a different target"
    | otherwise -> (map (write "EXTEND" existingTTL . pure) (Map.elems missing), [label <> " has a different TTL" | not sameTTL])
    where
      missing = Map.withoutKeys wanted existing
      existingTTL = case actual of
        Just live | not (Set.null existing) -> live.ttl
        _ -> ttl
      sameTTL = ttl == existingTTL
  where
    existing = maybe Set.empty (.active) actual
    disabled = maybe False (.disabled) actual
    label = name <> " " <> kind
    report reason = ([], [label <> " " <> reason])
    -- EXTEND rebuilds from an active-only backend lookup in PowerDNS 5.1.7.
    -- Neither it nor a replacement may silently discard disabled records.
    blocked = report "contains disabled records"
    patch :: Text -> [Pair] -> Value
    patch action fields = object (["name" .= name, "type" .= kind, "changetype" .= action] ++ fields)
    write action ttl values =
      patch action ["ttl" .= ttl, "records" .= [object ["content" .= v, "disabled" .= False] | v <- values]]
