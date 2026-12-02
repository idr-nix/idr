-- Compare exact IKE identities before letting charon associate a PSK.
module IDR.IPsec.Identity (validate) where

import Control.Monad (forM_, guard)
import Data.Aeson (FromJSON (..), withObject, (.:))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (digitToInt, isAscii, isDigit, isHexDigit, isLetter)
import Data.IP (IP)
import Data.List (isPrefixOf, sort)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.IPsec.Network (readProfile)
import IDR.IPsec.Policy (Permission (..))
import MAlonzo.Code.IDR.IPsec.Foreign (credentialPermission)
import Text.ParserCombinators.ReadP
import Text.Read (readMaybe)

data Site = Site {local :: Text, remote :: Text, psk :: Bool}

instance FromJSON Site where
  parseJSON = withObject "IKE site" $ \site -> Site <$> site .: "localId" <*> site .: "remoteId" <*> site .: "psk"

data Identity
  = Address IP
  | DNS Text
  | Email Text
  | KeyID ByteString
  | DistinguishedName [([Integer], Text)]
  deriving (Eq)

validate :: FilePath -> IO ()
validate path = do
  sites <- readProfile path
  keys <- fmap (filter (psk . snd . snd)) $
    traverse (\(name, site) -> do
      localId <- exactIdentity (local site)
      remoteId <- exactIdentity (remote site)
      pure (name, ((localId, remoteId), site))) (M.toList sites)
  forM_ keys $ \(name, ((_, remoteId), _)) ->
    forM_ keys $ \(other, ((otherLocal, otherRemote), _)) ->
      if name == other
        then pure ()
        else case credentialPermission (remoteId == otherLocal) (remoteId == otherRemote) of
          Allow -> pure ()
          Deny -> fail (name ++ ": another PSK site uses the same remote IKE identity")

exactIdentity :: Text -> IO Identity
exactIdentity raw
  | Just value <- T.stripPrefix "@#" raw =
      maybe (fail invalid) (pure . KeyID) (hexBytes (T.unpack value))
  | looksLikeDN raw =
      maybe (fail "An IKE distinguished name must specify an exact identity") (pure . DistinguishedName) (parseDN raw)
  | Just value <- readMaybe (T.unpack raw) =
      if value `elem` ["0.0.0.0", "::"] || T.isInfixOf "%" raw
        then fail "An IKE identity must be a specific unscoped address"
        else pure (Address value)
  | looksLikeRange raw = fail "An IKE identity must not be an address range"
  | label (maybe raw id (T.stripPrefix "@" raw)) = pure (DNS (T.toLower (T.dropWhile (== '@') raw)))
  | [user, domain] <- T.splitOn "@" raw, label user && label domain = pure (Email (T.toLower raw))
  | otherwise = fail invalid
  where
    invalid = "Expected an exact IKE address, DNS name, email, distinguished name or hex key ID"
    label = all (\part -> not (T.null part) && T.all labelChar part) . T.splitOn "."
    labelChar c = isAscii c && (isLetter c || isDigit c || c `elem` ['_', '-'])
    looksLikeDN value = case T.breakOn "=" value of
      (name, rest) -> not (T.null name || T.null rest) && T.all (\c -> isAscii c && (isLetter c || isDigit c || c == '.')) name
    looksLikeRange value = case T.splitOn "-" value of
      [start, end] -> all (\part -> not (T.null part) && T.all (\c -> isDigit c || c == '.') part) [start, end]
      _ -> False

hexBytes :: String -> Maybe ByteString
hexBytes value = do
  guard (not (null value))
  BS.pack <$> pairs value
  where
    pairs [] = Just []
    pairs (a : b : rest) | isHexDigit a && isHexDigit b =
      (fromIntegral (16 * digitToInt a + digitToInt b) :) <$> pairs rest
    pairs _ = Nothing

-- Compare OIDs so short and numeric names agree, independent of RDN order
-- and case. Keep the same literal and escaped values as the old parser.
parseDN :: Text -> Maybe [([Integer], Text)]
parseDN value = case readP_to_S (dn <* eof) (T.unpack value) of
  [(fields, "")] -> Just (sort fields)
  _ -> Nothing
  where
    dn = concat <$> sepBy1 (sepBy1 field (char '+')) (char ',' >> munch (== ' '))
    field = do
      name <- munch1 (\c -> isAscii c && (isLetter c || isDigit c || c == '.'))
      _ <- char '='
      oid <- maybe pfail pure (attributeOID name)
      content <- encoded <++ literal
      guard (not (T.isInfixOf "*" content))
      pure (oid, T.toCaseFold content)
    encoded = do
      _ <- char '#'
      hex <- munch1 isHexDigit
      maybe pfail text (hexBytes hex)
    literal = do
      suffix <- look
      -- charon trims edge spaces and skips leading equals signs in DNs.
      -- Reject those spellings before comparing exact PSK owners.
      guard (not (any (`isPrefixOf` suffix) [" ", "=", "#"]))
      parts <- many atom
      case reverse parts of
        (_, True) : _ -> pfail
        _ -> text (BS.concat (map fst parts))
    atom = ((, False) <$> escaped) <++ do
      c <- satisfy (`notElem` ['\\', ',', '+', '"', '<', '>', ';', '\NUL'])
      pure (character c, c == ' ')
    text = either (const pfail) pure . TE.decodeUtf8'
    escaped = char '\\' *> (octet <++ (character <$> satisfy (\c -> c `elem` ['\\', ',', '+', '"', '<', '>', ';', '=', ' ', '#'])))
    octet = do
      a <- satisfy isHexDigit
      b <- satisfy isHexDigit
      pure (BS.singleton (fromIntegral (16 * digitToInt a + digitToInt b)))
    character = TE.encodeUtf8 . T.singleton

attributeOID :: String -> Maybe [Integer]
attributeOID name = case lookup name known of
  Just oid -> Just oid
  Nothing -> do
    parts <- traverse (readMaybe . T.unpack) (T.splitOn "." (T.pack name))
    case parts of
      top : second : rest
        | top >= 0 && top <= 2 && second >= 0 && (top == 2 || second < 40) && all (>= 0) rest -> Just parts
      _ -> Nothing
  where
    known =
      [(short, [2, 5, 4, suffix]) | (short, suffix) <- [("CN", 3), ("C", 6), ("L", 7), ("ST", 8), ("STREET", 9), ("O", 10), ("OU", 11)]]
        ++ [("DC", [0, 9, 2342, 19200300, 100, 1, 25]), ("UID", [0, 9, 2342, 19200300, 100, 1, 1])]
