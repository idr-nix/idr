-- The addresses of the gateway's workload, which generations listen and relay
-- on.
module IDR.Coturn.Supervisor.Network
  ( Addresses (..),
    lookAround,
    waitForAddresses,
    linkAddress,
  )
where

import Control.Concurrent (threadDelay)
import Data.Aeson (ToJSON (..), object, (.=))
import Data.Maybe (isJust)
import Data.Text (Text)
import IDR.Coturn.Supervisor.Settings (Gateway (..), Relay (..))
import IDR.Sip.Network (Public (Public), deviceAddresses, ipv4, ipv6, meshDevice, publicAddresses, publishDevice)

-- The workload's mesh address; its addresses on the link that the host
-- forwards published ports to; and the host's public addresses, one of each
-- family.
data Addresses = Addresses
  { meshAddress :: Text,
    link4 :: Maybe Text,
    link6 :: Maybe Text,
    public4 :: Maybe Text,
    public6 :: Maybe Text
  }
  deriving (Eq)

instance ToJSON Addresses where
  toJSON found =
    object
      [ "mesh" .= meshAddress found,
        "link4" .= link4 found,
        "link6" .= link6 found,
        "public4" .= public4 found,
        "public6" .= public6 found
      ]

-- The addresses now, or nothing while the workload lacks what the gateway
-- needs: a mesh address, and with public listeners or relays, a public
-- address and the link address of its family.
lookAround :: Gateway -> IO (Maybe Addresses)
lookAround gateway = do
  let needsPublic = public gateway || relay gateway == Internet
  meshes <- ipv6 <$> deviceAddresses meshDevice
  -- A gateway without public listeners or relays may have no such link.
  link <- if needsPublic then deviceAddresses publishDevice else pure []
  known <- publicAddresses
  let Public host4 host6 = known
      -- A family serves only with both the host's address and the link's.
      own4 = host4 >> ipv4 link
      own6 = host6 >> ipv6 link
      served mesh' =
        Addresses
          { meshAddress = mesh',
            link4 = own4,
            link6 = own6,
            public4 = own4 >> host4,
            public6 = own6 >> host6
          }
  pure $ case meshes of
    Just mesh'
      | not needsPublic -> Just (Addresses mesh' Nothing Nothing Nothing Nothing)
      | isJust own4 || isJust own6 -> Just (served mesh')
    _ -> Nothing

-- The addresses, once the mesh has given them, for a while.
waitForAddresses :: Gateway -> IO Addresses
waitForAddresses gateway = wait (120 :: Int)
  where
    wait left = do
      found <- lookAround gateway
      case found of
        Just addresses -> pure addresses
        Nothing
          | left <= 0 -> fail "the workload has no mesh address, or the host no public address with a link address of its family"
          | otherwise -> threadDelay 1000000 >> wait (left - 1)

-- The link addresses that public traffic arrives at.
linkAddress :: Addresses -> [Text]
linkAddress found = [address | Just address <- [link4 found, link6 found]]
