module IDR.LiveKit.Token (signToken) where

import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac)
import Data.Aeson (encode, object, (.=))
import Data.Aeson.Types (Pair)
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString.Base64.URL qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)

signToken :: Text -> Text -> [Pair] -> IO ByteString
signToken issuer secret grants = do
  now <- floor <$> getPOSIXTime :: IO Integer
  let payload = object (grants ++ ["iss" .= issuer, "exp" .= (now + 30)])
      header = Base64.encodeUnpadded "{\"alg\":\"HS256\",\"typ\":\"JWT\"}"
      body = header <> "." <> Base64.encodeUnpadded (BL.toStrict (encode payload))
      signature = hmac (TE.encodeUtf8 secret) body :: HMAC SHA256
  pure (body <> "." <> Base64.encodeUnpadded (convert signature))
