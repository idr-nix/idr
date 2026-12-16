{-# LANGUAGE OverloadedStrings #-}

-- Each workload's DNS view lists the peers WireGuard has installed for it, by
-- service ID below mesh, and the names it resolves to them.
module IDR.Mesh.Dns (prepareView, writeZone, writeNames, writeRouted, validDnsAddress) where

import Control.Exception (finally)
import Control.Monad (forM_, unless, when)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Mesh.Common
import IDR.Mesh.Identity (InstanceName, ServiceId, instanceNameText, lowerHex, serviceIdText)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (isAbsolute, takeDirectory)
import System.IO.Error (catchIOError, isAlreadyExistsError)
import System.Posix.Files (createLink, setFileMode)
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

renderZone :: Text -> Text -> Map Text AddressWeights -> Map Text Text -> [Text] -> Integer -> Text
renderZone origin nameserver records aliases services serial =
  T.unlines $
    [ "$ORIGIN " <> origin,
      "$TTL 5",
      soaPrefix origin <> T.pack (show serial) <> soaSuffix,
      origin <> " IN NS " <> host,
      host <> " IN AAAA " <> nameserver
    ]
      ++ [name <> " IN AAAA " <> address | (name, addresses) <- Map.toList records, address <- Map.keys addresses]
      ++ [name <> " IN CNAME " <> target | (name, target) <- Map.toList aliases]
      ++ services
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

-- Reserve this serial for the empty view. If netd reads a missing file
-- just before setup creates it, CoreDNS must still see the serial change.
initialSerial :: Integer
initialSerial = 1

-- CoreDNS loads every view, even before its workload or router starts.
-- Link the finished file into place only if netd hasn't published one.
prepareView :: Text -> FilePath -> FilePath -> [(ServiceId, FilePath)] -> IO ()
prepareView nameserver zone names routes =
  forM_ (("mesh.", zone) : (".", names) : [(meshName service, path) | (service, path) <- routes]) $ \(origin, path) -> do
    prepareDirectory nameserver path
    seed (path ++ ".weights") ""
    seed path (TE.encodeUtf8 (renderZone origin nameserver Map.empty Map.empty [] initialSerial))
  where
    seed path contents = do
      exists <- doesFileExist path
      unless exists $ do
        let initial = path ++ ".initial"
        atomicWriteWithMode 0o644 initial contents
        (createLink initial path `catchIOError` \e -> unless (isAlreadyExistsError e) (ioError e))
          `finally` removeIfExists initial

-- Only the DNS readers group can enter the parent of the zone directories, so
-- the zone itself can be readable by everyone who gets there.
prepareDirectory :: Text -> FilePath -> IO ()
prepareDirectory nameserver output = do
  unless (validDnsAddress nameserver) $ fail "Mesh DNS nameserver must be a full lowercase IPv6 ULA"
  unless (isAbsolute output) $ fail "Mesh DNS zone path must be absolute"
  createDirectoryIfMissing False (takeDirectory output)
  setFileMode (takeDirectory output) 0o755

writeZoneFile :: Text -> Text -> FilePath -> Map Text AddressWeights -> Map Text Text -> [Text] -> IO ()
writeZoneFile origin nameserver output records aliases services = do
  prepareDirectory nameserver output
  previous <- readOptionalFile output >>= traverse (either (fail . show) pure . TE.decodeUtf8')
  serial <- either fail pure $ maybe (Right initialSerial) (zoneSerial origin) previous
  let render = renderZone origin nameserver records aliases services
      next
        | serial == 4294967295 = 1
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

type Services = Map ServiceId (Map Text Int)

srvRecords :: Services -> Map ServiceId AddressWeights -> Members -> [Text]
srvRecords services ready installed =
  [ owner <> "." <> meshName service <> " IN SRV 0 0 " <> T.pack (show port) <> " " <> instanceNameText label <> "." <> meshName service
  | (service, address, Just label) <- installed,
    Just addresses <- [Map.lookup service ready],
    Map.member address addresses,
    (owner, port) <- Map.toList (Map.findWithDefault Map.empty service services)
  ]

-- `labelled` are the members again under their further labels, which no SRV
-- record names.
writeZone :: Services -> Text -> FilePath -> Map ServiceId AddressWeights -> Members -> Members -> IO ()
writeZone services nameserver output peers installed labelled =
  writeZoneFile "mesh." nameserver output (Map.mapKeys meshName peers <> members (installed ++ labelled)) Map.empty (srvRecords services peers installed)

-- The names the workload resolves to its installed peers, each with a peer's
-- mesh address.
writeNames :: Text -> FilePath -> [(Text, ServiceId)] -> Map ServiceId AddressWeights -> IO ()
writeNames nameserver output names peers =
  writeZoneFile "." nameserver output records aliases []
  where
    available = [(name <> ".", meshName service, addresses) | (name, service) <- names, Just addresses <- [Map.lookup service peers]]
    -- CoreDNS matches weights after rewriting an exact answer back to
    -- the requested name. Wildcard answers keep the service's AAAA owner.
    wildcard = T.isPrefixOf "*."
    records =
      Map.fromList [(target, addresses) | (_, target, addresses) <- available]
        <> Map.fromList [(name, addresses) | (name, _, addresses) <- available, not (wildcard name)]
    aliases = Map.fromList [("wildcard." <> target, target) | (name, target, _) <- available, wildcard name]

-- The instances of a peer service that a linked workload forwards, in the
-- zone of the service's name in a view that reaches it through that workload.
writeRouted :: Services -> Text -> FilePath -> ServiceId -> AddressWeights -> Members -> IO ()
writeRouted services nameserver output service addresses installed =
  writeZoneFile origin nameserver output (Map.singleton origin addresses <> members (filter (\(owner, _, _) -> owner == service) installed)) Map.empty (srvRecords services (Map.singleton service addresses) installed)
  where
    origin = meshName service
