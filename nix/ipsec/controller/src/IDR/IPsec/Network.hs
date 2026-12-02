-- The IP objects used by the controllers, queried from iproute2 as JSON.
module IDR.IPsec.Network where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString qualified as BS
import Data.IP (AddrRange, IP (..), IPv4, IPv6, makeAddrRange)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.Process (ChildStderr (InheritStderr), callChild, readProcessBytes)
import System.Exit (ExitCode (ExitSuccess))
import Text.Read (readMaybe)

data Prefix = Prefix4 (AddrRange IPv4) | Prefix6 (AddrRange IPv6) deriving (Eq, Ord)

instance Show Prefix where
  show (Prefix4 prefix) = show prefix
  show (Prefix6 prefix) = show prefix

instance FromJSON Prefix where
  parseJSON = withText "IP prefix" (maybe (fail "Invalid IP prefix") pure . parsePrefix)

parsePrefix :: Text -> Maybe Prefix
parsePrefix value
  | T.isInfixOf "/" value =
      if T.isInfixOf ":" value
        then Prefix6 <$> readMaybe (T.unpack value)
        else Prefix4 <$> readMaybe (T.unpack value)
  | otherwise = hostPrefix <$> readMaybe (T.unpack value)

parseIP :: Text -> Parser IP
parseIP = maybe (fail "Invalid IP address") pure . readMaybe . T.unpack

hostPrefix :: IP -> Prefix
hostPrefix (IPv4 address) = Prefix4 (makeAddrRange address 32)
hostPrefix (IPv6 address) = Prefix6 (makeAddrRange address 128)

family :: Prefix -> String
family (Prefix4 _) = "-4"
family (Prefix6 _) = "-6"

ipFamily :: IP -> String
ipFamily = family . hostPrefix

ip :: [String] -> IO ()
ip = callChild "ip"

ipJSON :: FromJSON a => [String] -> IO a
ipJSON args = do
  (status, result) <- readProcessBytes InheritStderr "ip" (["-json", "-N"] ++ args)
  case status of
    ExitSuccess -> either fail pure (eitherDecodeStrict' result)
    _ -> fail ("ip " ++ unwords args ++ " failed (" ++ show status ++ ")")

data Link = Link
  { interfaceName :: String,
    group :: Maybe Value,
    flags :: [Text],
    kind :: Maybe Text,
    info :: Object
  }

instance FromJSON Link where
  parseJSON = withObject "ip link" $ \row -> do
    linkInfo <- row .:? "linkinfo" .!= mempty
    Link
      <$> row .: "ifname"
      <*> row .:? "group"
      <*> row .:? "flags" .!= []
      <*> linkInfo .:? "info_kind"
      <*> linkInfo .:? "info_data" .!= mempty

links :: [String] -> IO [Link]
links namespace = ipJSON (namespace ++ ["-details", "link", "show"])

data Route = Route
  { destination :: Text,
    device :: Maybe String,
    preferredSource :: Maybe IP,
    metric :: Maybe Int
  }

instance FromJSON Route where
  parseJSON = withObject "ip route" $ \row ->
    Route <$> row .: "dst" <*> row .:? "dev" <*> (row .:? "prefsrc" >>= traverse parseIP) <*> row .:? "metric"

-- Filter by both protocol and metric. Linux displays a default route without
-- its prefix, which must be restored before comparing it with the profile.
routes :: [String] -> String -> String -> Int -> IO [(Prefix, Route)]
routes namespace kind' protocol metric' = concat <$> traverse fromFamily [("-4", "0.0.0.0/0"), ("-6", "::/0")]
  where
    fromFamily (flag, defaultPrefix) = do
      rows <- ipJSON (namespace ++ [flag, "route", "show", "type", kind', "proto", protocol])
      traverse (routePrefix defaultPrefix) (filter ((== Just metric') . metric) rows)
    routePrefix defaultPrefix row = do
      let prefix = if destination row == "default" then defaultPrefix else destination row
      network <- maybe (fail ("Invalid route destination " ++ T.unpack prefix)) pure (parsePrefix prefix)
      pure (network, row)

readProfile :: FromJSON a => FilePath -> IO a
readProfile path = BS.readFile path >>= either fail pure . eitherDecodeStrict'
