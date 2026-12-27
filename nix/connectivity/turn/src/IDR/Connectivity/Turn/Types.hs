module IDR.Connectivity.Turn.Types
  ( Server (..),
    Mode (..),
    Username (..),
    Password (..),
    TurnError (..),
    Held (..),
    Assigned (..),
  )
where

import Control.Exception (Exception (..), IOException)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC

data Server = Server
  { -- | The host name in its certificate.
    domain :: ByteString,
    -- | A PEM file with the only certificate authorities to trust, or the
    -- system's when absent.
    certificateAuthority :: Maybe FilePath,
    -- | Expected TURN realm, if different from the host name.
    realm :: Maybe ByteString
  }
  deriving stock (Eq, Show)

data Mode = UDP | DTLS | TLS
  deriving stock (Eq, Ord, Show, Enum, Bounded)

newtype Username = Username ByteString
  deriving stock (Eq, Show)

newtype Password = Password ByteString
  deriving stock (Eq)

instance Show Password where
  show _ = "Password"

data TurnError
  = -- | The server did not answer in time.
    TimedOut
  | -- | The socket failed.
    Unreachable IOException
  | -- | The secure connection or the server's certificate failed.
    Untrusted String
  | -- | The server did not accept the credentials.
    Unauthorized
  | -- | The server refused a request, with this STUN error code.
    Refused Int
  | -- | An answer or argument that cannot be used.
    Unexpected String
  | -- | The connection to the server, or the allocation, has ended.
    Lost
  deriving stock (Eq, Show)

instance Exception TurnError where
  displayException = \case
    TimedOut -> "the server does not answer"
    Unreachable e -> "cannot reach the server: " ++ displayException e
    Untrusted reason -> "the secure connection failed: " ++ BC.unpack (BC.map printable (BC.pack reason))
    Unauthorized -> "the server does not accept the credentials"
    Refused code -> "the server refused the request with error " ++ show code
    Unexpected what -> "unexpected " ++ what
    Lost -> "the connection has ended"
    where
      printable c = if c >= ' ' && c <= '~' then c else '?'

-- The kernel's twins.

-- | A channel's number, its peer and until when the server may hold it.
data Held = Held Integer Integer Integer

-- | The number for a peer, and all that are held now.
data Assigned = Assigned Integer [Held]
