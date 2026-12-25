-- The addresses of the gateway's workload, which generations listen and relay
-- on.
module IDR.Coturn.Supervisor.Network
  ( Addresses (..),
    lookAround,
    waitForAddresses,
    linkAddress,
    listenerAddresses,
  )
where

import Control.Concurrent (threadDelay)
import Data.Aeson (ToJSON (..), object, (.=))
import Data.ByteString qualified as BS
import Data.Maybe (isJust, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Coturn.Supervisor.Settings (Gateway (..), Relay (..))
import IDR.Sip.Network (Public (Public), deviceAddresses, ipv4, ipv6, meshDevice, outputOf, publicAddresses, publishDevice)
import System.Exit (ExitCode (ExitSuccess))

-- The workload's mesh address, if it is in a mesh; its addresses on the link
-- that the host forwards published ports to; the host's public addresses, one
-- of each family; and the address of relays between the gateway's clients.
data Addresses = Addresses
  { meshAddress :: Maybe Text,
    link4 :: Maybe Text,
    link6 :: Maybe Text,
    public4 :: Maybe Text,
    public6 :: Maybe Text,
    privateAt :: [Text],
    relayAt :: Maybe Text
  }
  deriving (Eq)

instance ToJSON Addresses where
  toJSON found =
    object
      [ "mesh" .= meshAddress found,
        "link4" .= link4 found,
        "link6" .= link6 found,
        "public4" .= public4 found,
        "public6" .= public6 found,
        "private" .= privateAt found,
        "relay" .= relayAt found
      ]

-- The addresses now, or nothing while the workload lacks what the gateway
-- needs: a mesh address in a mesh, the address of local relays, and with
-- public listeners or relays, a public address and the link address of its
-- family. Outside a mesh nothing tells the public address, which only relays
-- to the internet advertise: the link address suffices.
lookAround :: Gateway -> IO (Maybe Addresses)
lookAround gateway = do
  let needsPublic = public gateway || relay gateway == Internet
      needsLocal = not (inMesh gateway)
  meshes <- if inMesh gateway then ipv6 <$> deviceAddresses meshDevice else pure Nothing
  -- A gateway without public listeners or relays may have no such link.
  link <- if needsPublic || needsLocal || relay gateway == Local then deviceAddresses publishDevice else pure []
  known <- publicAddresses
  -- The attachment keeps these addresses through a tunnel rekey or outage.
  -- Test the assigned address independently of the tunnel's current route.
  privateReady <- and <$> mapM assigned (privateAddresses gateway)
  let Public host4 host6 = known
      -- A family serves only with both the host's address and the link's.
      reached host address
        | needsLocal = address
        | needsPublic = host >> address
        | otherwise = Nothing
      own4 = reached host4 (ipv4 link)
      own6 = reached host6 (ipv6 link)
      relayed = if relay gateway == Local then ipv6 link else Nothing
      served =
        Addresses
          { meshAddress = meshes,
            link4 = own4,
            link6 = own6,
            public4 = own4 >> host4,
            public6 = own6 >> host6,
            privateAt = privateAddresses gateway,
            relayAt = relayed
          }
      ready =
        and
          [ privateReady,
            not (inMesh gateway) || isJust meshes,
            not (needsPublic || needsLocal) || isJust own4 || isJust own6,
            relay gateway /= Local || isJust relayed
          ]
  pure (if ready then Just served else Nothing)
  where
    assigned address = do
      let bits = if T.any (== ':') address then "/128" else "/32"
      (status, rows) <- outputOf "ip" ["-o", "address", "show", "scope", "global", "-tentative", "to", T.unpack address ++ bits]
      pure (status == ExitSuccess && not (BS.null rows))

-- The addresses, once the network has given them, for a while.
waitForAddresses :: Gateway -> IO Addresses
waitForAddresses gateway = wait (120 :: Int)
  where
    wait left = do
      found <- lookAround gateway
      case found of
        Just addresses -> pure addresses
        Nothing
          | left <= 0 -> fail ("the workload lacks its mesh, local, published, or configured private addresses: " ++ show (privateAddresses gateway))
          | otherwise -> threadDelay 1000000 >> wait (left - 1)

-- The link addresses that public traffic arrives at.
linkAddress :: Addresses -> [Text]
linkAddress found = [address | Just address <- [link4 found, link6 found]]

-- Both turnserver and the generation switch must use the same private
-- listener addresses, including when the relay is on the mesh.
listenerAddresses :: Gateway -> Maybe Text -> [Text] -> [Text]
listenerAddresses gateway mesh published =
  [address | public gateway || not (inMesh gateway), address <- published] ++ maybeToList mesh ++ [address | privateListeners gateway, address <- privateAddresses gateway]
