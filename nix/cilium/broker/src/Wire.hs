-- What the plugin in the worker and the broker on the host say to each
-- other: one packet each way on a connection of its own.
module Wire
  ( Refusal (..),
    Request (..),
    Attachment (..),
    Sandbox,
    sandboxText,
    Interface,
    interfaceText,
    Name,
    nameText,
    Pod (..),
    Reply (..),
    failure,
    tryAgain,
    refused,
    parseRequest,
  )
where

import Control.Exception (Exception (displayException))
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower, isDigit)
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Decision (Command (..))
import GHC.Generics (Generic)

-- A request that the broker does not serve.
newtype Refusal = Refusal String deriving (Show)

instance Exception Refusal where displayException (Refusal reason) = reason

data Request = Version | Status | Act Command Attachment

data Attachment = Of
  { sandbox :: Sandbox,
    interface :: Interface,
    pod :: Pod,
    -- The file name of the namespace, when a descriptor comes with it.
    network :: Maybe Name
  }

-- These become file names and parts of CNI_ARGS.
newtype Sandbox = Sandbox Text deriving (Eq, Ord)

newtype Interface = Interface Text deriving (Eq, Ord)

newtype Name = Name Text deriving (Eq)

sandboxText :: Sandbox -> Text
sandboxText (Sandbox t) = t

interfaceText :: Interface -> Text
interfaceText (Interface t) = t

nameText :: Name -> Text
nameText (Name t) = t

-- A deletion may leave fields empty.
data Pod = Pod {namespace, name, uid :: Text} deriving (Eq, Generic)

checked :: String -> (Text -> Bool) -> (Text -> a) -> Value -> Parser a
checked what valid make = withText what $ \t -> do
  unless (valid t) $ fail ("invalid " ++ what)
  pure (make t)

instance FromJSON Sandbox where
  parseJSON = checked "sandbox ID" (\t -> T.length t == 64 && T.all hex t) Sandbox

instance ToJSON Sandbox where toJSON = toJSON . sandboxText

instance FromJSON Interface where
  parseJSON = checked "interface" valid Interface
    where
      valid t = case T.stripPrefix "eth" t of
        Just n -> not (T.null n) && T.length n <= 3 && T.all isDigit n
        Nothing -> False

instance ToJSON Interface where toJSON = toJSON . interfaceText

instance FromJSON Name where
  parseJSON = checked "namespace name" valid Name
    where
      valid t = case T.stripPrefix "cni-" t of
        Just rest -> not (T.null rest) && T.length rest <= 64 && T.all (\c -> hex c || c == '-') rest
        Nothing -> False

instance ToJSON Name where toJSON = toJSON . nameText

instance FromJSON Pod where
  parseJSON = withObject "Pod" $ \o -> do
    only ["namespace", "name", "uid"] o
    Pod
      <$> (o .: "namespace" >>= checked "Pod namespace" (label 63 ['-']) id)
      <*> (o .: "name" >>= checked "Pod name" (label 253 ['-', '.']) id)
      <*> (o .: "uid" >>= checked "Pod UID" (label 64 ['-']) id)
    where
      label size extra t = T.length t <= size && T.all (\c -> isAsciiLower c || isDigit c || c `elem` (extra :: String)) t

instance ToJSON Pod

hex :: Char -> Bool
hex c = isDigit c || (c >= 'a' && c <= 'f')

only :: [Key] -> Object -> Parser ()
only allowed o =
  unless (all (`elem` allowed) (KM.keys o)) $ fail "unexpected field"

parseRequest :: ByteString -> Either String Request
parseRequest bytes = eitherDecodeStrict' bytes >>= parseEither request
  where
    request = withObject "request" $ \o -> do
      version <- o .: "version"
      unless (version == (1 :: Int)) $ fail "unsupported version"
      command <- o .: "command"
      case command :: Text of
        "VERSION" -> Version <$ only ["version", "command"] o
        "STATUS" -> Status <$ only ["version", "command"] o
        "ADD" -> full Add o
        "CHECK" -> full Check o
        "DEL" -> attachment Delete o
        _ -> fail "unsupported command"
    attachment command o = do
      only ["version", "command", "sandbox", "interface", "pod", "network"] o
      Act command <$> (Of <$> o .: "sandbox" <*> o .: "interface" <*> o .: "pod" <*> o .:? "network")
    full command o = do
      parsed <- attachment command o
      case parsed of
        Act _ a -> do
          when (any T.null [a.pod.namespace, a.pod.name, a.pod.uid]) $ fail "incomplete Pod identity"
          when (isNothing a.network) $ fail "no network namespace"
        _ -> pure ()
      pure parsed

-- The exit status and standard output of the plugin.
data Reply = Reply {status :: Int, output :: Text} deriving (Generic)

instance FromJSON Reply

instance ToJSON Reply

failure :: Int -> String -> Reply
failure code message =
  Reply 1 . TE.decodeUtf8 . BL.toStrict . encode $
    object ["cniVersion" .= ("1.0.0" :: Text), "code" .= code, "msg" .= ("Cilium CNI broker: " <> message)]

-- The runtime repeats a request after code 11. Codes from 100 belong to the
-- plugin.
tryAgain, refused :: String -> Reply
tryAgain = failure 11
refused = failure 100
