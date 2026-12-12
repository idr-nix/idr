{-# LANGUAGE OverloadedStrings #-}

-- Each workload's DNS view lists the peers WireGuard has installed for it, by
-- service ID below mesh, and the names it resolves to them.
module IDR.Mesh.Dns (writeZone, writeNames, writeRouted, validDnsAddress) where

import Control.Monad (unless, when)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Mesh.Common
import IDR.Mesh.Identity (InstanceName, ServiceId, instanceNameText, lowerHex, serviceIdText)
import System.Directory (createDirectoryIfMissing)
import System.FilePath (isAbsolute, takeDirectory)
import System.Posix.Files (setFileMode)
import Text.Read (readMaybe)

validDnsAddress :: Text -> Bool
validDnsAddress address =
  let groups = T.splitOn ":" address
   in "fd" `T.isPrefixOf` address && length groups == 8 && all (lowerHex 4) groups

soaPrefix :: Text -> Text
soaPrefix origin = origin <> " IN SOA ns.mesh. hostmaster.mesh. "

soaSuffix :: Text
soaSuffix = " 30 30 3600 30"

type AddressWeights = Map Text Int

renderZone :: Text -> Text -> Map Text AddressWeights -> Map Text Text -> Integer -> Text
renderZone origin nameserver records aliases serial =
  T.unlines $
    [ "$ORIGIN " <> origin,
      "$TTL 5",
      soaPrefix origin <> T.pack (show serial) <> soaSuffix,
      origin <> " IN NS " <> host,
      host <> " IN AAAA " <> nameserver
    ]
      ++ [name <> " IN AAAA " <> address | (name, addresses) <- Map.toList records, address <- Map.keys addresses]
      ++ [name <> " IN CNAME " <> target | (name, target) <- Map.toList aliases]
  where
    -- The nameserver's name lies in the zone.
    host = if origin == "." then "ns.mesh." else "ns." <> origin

-- CoreDNS accepts weights 1..255 and gives unlisted addresses weight 1.
-- Reduce each answer's ratio exactly when possible; otherwise round to
-- the nearest representable weight while keeping every address selectable.
renderWeights :: Map Text AddressWeights -> Text
renderWeights = T.unlines . concatMap domain . Map.toList
  where
    domain (name, addresses) =
      let capacity = Map.map (\w -> if w >= 1 && w <= 10000 then w else 1) addresses
          divisor = Map.foldl' gcd 0 capacity
          largest = Map.foldl' max 1 capacity
          scale w
            | largest <= 255 * divisor = w `div` divisor
            | otherwise = max 1 ((255 * w + largest `div` 2) `div` largest)
          entries = [ip <> " " <> T.pack (show n) | (ip, w) <- Map.toList capacity, let n = scale w, n /= 1]
       in if null entries then [] else name : entries

zoneSerial :: Text -> Text -> Either String Integer
zoneSerial origin content =
  case [digits | line <- T.lines content, Just digits <- [extract line]] of
    [digits] | Just n <- readMaybe (T.unpack digits), n >= 1 && n <= 4294967295 -> Right n
    _ -> Left "Mesh DNS zone must contain one generated SOA with a serial in [1, 4294967295]"
  where
    extract line = do
      body <- T.stripPrefix (soaPrefix origin) line
      digits <- T.stripSuffix soaSuffix body
      if T.null digits || T.any (\c -> c < '0' || c > '9') digits then Nothing else Just digits

-- Only the DNS readers group can enter the parent of the zone directories, so
-- the zone itself can be readable by everyone who gets there.
writeZoneFile :: Text -> Text -> FilePath -> Map Text AddressWeights -> Map Text Text -> IO ()
writeZoneFile origin nameserver output records aliases = do
  unless (validDnsAddress nameserver) $ fail "Mesh DNS nameserver must be a full lowercase IPv6 ULA"
  unless (isAbsolute output) $ fail "Mesh DNS zone path must be absolute"
  createDirectoryIfMissing False (takeDirectory output)
  setFileMode (takeDirectory output) 0o755
  previous <- readOptionalFile output >>= traverse (either (fail . show) pure . TE.decodeUtf8')
  serial <- either fail pure $ maybe (Right 1) (zoneSerial origin) previous
  let render = renderZone origin nameserver records aliases
      next
        | previous == Nothing || serial == 4294967295 = 1
        | otherwise = serial + 1
      weightFile = output ++ ".weights"
      weights = TE.encodeUtf8 (renderWeights records)
  oldWeights <- readOptionalFile weightFile
  when (oldWeights /= Just weights) $ atomicWriteWithMode 0o644 weightFile weights
  when (previous /= Just (render serial)) $
    atomicWriteWithMode 0o644 output (TE.encodeUtf8 (render next))

meshName :: ServiceId -> Text
meshName service = serviceIdText service <> ".mesh."

type Members = [(ServiceId, Text, Maybe InstanceName)]

-- Cluster members must resolve one another before they can become ready.
members :: Members -> Map Text AddressWeights
members installed =
  Map.fromList
    [ (instanceNameText label <> "." <> meshName service, Map.singleton address 1)
    | (service, address, Just label) <- installed
    ]

writeZone :: Text -> FilePath -> Map ServiceId AddressWeights -> Members -> IO ()
writeZone nameserver output peers installed =
  writeZoneFile "mesh." nameserver output (Map.mapKeys meshName peers <> members installed) Map.empty

-- The names the workload resolves to its installed peers, each with a peer's
-- mesh address.
writeNames :: Text -> FilePath -> [(Text, ServiceId)] -> Map ServiceId AddressWeights -> IO ()
writeNames nameserver output names peers =
  writeZoneFile "." nameserver output records aliases
  where
    available = [(name <> ".", meshName service, addresses) | (name, service) <- names, Just addresses <- [Map.lookup service peers]]
    -- CoreDNS matches weights against the owner of the AAAA record. Wildcard
    -- answers acquire the query's name, so point them at a fixed owner and
    -- include its addresses in this view to answer in one lookup.
    wildcard = T.isPrefixOf "*."
    records = Map.fromList [(if wildcard name then target else name, addresses) | (name, target, addresses) <- available]
    aliases = Map.fromList [(name, target) | (name, target, _) <- available, wildcard name]

-- The instances of a peer service that a linked workload forwards, in the
-- zone of the service's name in a view that reaches it through that workload.
writeRouted :: Text -> FilePath -> ServiceId -> AddressWeights -> Members -> IO ()
writeRouted nameserver output service addresses installed =
  writeZoneFile origin nameserver output (Map.singleton origin addresses <> members (filter (\(owner, _, _) -> owner == service) installed)) Map.empty
  where
    origin = meshName service
