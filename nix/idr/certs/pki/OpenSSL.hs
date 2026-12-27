module OpenSSL
  ( Subject (..),
    newKey,
    issue,
    crossSign,
    checkPair,
    subjectName,
    expiry,
    verify,
  )
where

import Control.Monad (unless, when)
import Data.Char (isAscii, isControl, isDigit)
import Data.List (dropWhileEnd, intercalate, stripPrefix)
import Data.Maybe (maybeToList)
import Data.Time (UTCTime, addUTCTime, defaultTimeLocale, formatTime, getCurrentTime, nominalDay, parseTimeM)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hPutStr, hSetEncoding, utf8, withFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcessWithExitCode)

data Subject = Subject
  { commonName :: Maybe String,
    organizations :: [String],
    dns :: [String],
    ips :: [String],
    uris :: [String],
    emails :: [String],
    domains :: [String],
    usages :: [String]
  }
  deriving (Eq, Show)

-- Keys go through stdin or a private directory, never a command argument.
-- Keep diagnostics private too, including errors parsing a malformed key.
openssl :: String -> [String] -> String -> IO String
openssl purpose args input = do
  (status, output, _) <- readProcessWithExitCode "openssl" args input
  case status of
    ExitSuccess -> pure output
    ExitFailure _ -> fail ("OpenSSL could not " ++ purpose)

newKey :: IO String
newKey = openssl "generate a key" ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"] ""

publicKey :: String -> IO String
publicKey = openssl "read a private key" ["pkey", "-passin", "pass:", "-pubout"]

checkPair :: String -> String -> IO ()
checkPair cert key = do
  expected <- openssl "read a certificate" ["x509", "-noout", "-pubkey"] cert
  actual <- publicKey key
  unless (actual == expected) (fail "The certificate and private key do not match")

subjectName :: String -> IO String
subjectName = openssl "read the certificate subject" ["x509", "-noout", "-subject", "-nameopt", "RFC2253"]

expiry :: String -> IO UTCTime
expiry cert = do
  date <- openssl "read certificate validity" ["x509", "-enddate", "-noout", "-dateopt", "iso_8601"] cert
  parseTimeM True defaultTimeLocale "notAfter=%Y-%m-%d %H:%M:%SZ" date

validity :: Maybe UTCTime -> Maybe (String, String) -> IO [String]
validity requested issuer = do
  now <- getCurrentTime
  limit <- traverse (expiry . fst) issuer
  let utc = formatTime defaultTimeLocale "%Y%m%d%H%M%SZ"
      ends = maybeToList requested ++ maybeToList limit
      end = if null ends then "99991231235959Z" else utc (minimum ends)
  when (any (<= now) ends) (fail "Certificate would already be expired")
  -- Allow for clock skew at deployment.
  pure ["-not_before", utc (addUTCTime (-3600) now), "-not_after", end]

signing :: FilePath -> (String, String) -> IO [String]
signing dir (cert, key) = do
  let ca = dir </> "ca.pem"
      secret = dir </> "ca.key"
  writeFile ca cert
  writeFile secret key
  pure ["-CA", ca, "-CAkey", secret]

-- Long-form entries keep commas in a URI and repeated organizations intact.
-- Quote OpenSSL configuration values, including variable expansion.
entry :: String -> String -> String
entry name value = name ++ "=\"" ++ concatMap escape value ++ "\""
  where
    escape c
      | c `elem` "\\\"$" = ['\\', c]
      | otherwise = [c]

constraints :: [String] -> [(String, String)]
constraints [] = []
constraints allowed =
  map address allowed
    ++ [("excluded;IP", "0.0.0.0/0.0.0.0") | not (any v4 allowed)]
    ++ [("excluded;IP", "::/::") | not (any v6 allowed)]
    ++ [("permitted;DNS", "none.invalid") | all (\n -> v4 n || v6 n) allowed]
  where
    v4 n = length (filter (== '.') n) == 3 && all (\c -> isDigit c || c == '.') n
    v6 = elem ':'
    address n
      | v4 n = ("permitted;IP", n ++ "/255.255.255.255")
      | v6 n = ("permitted;IP", n ++ "/ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
      | otherwise = ("permitted;DNS", dropWhileEnd (== '.') (maybe n ('.' :) (stripPrefix "*." n)))

configuration :: Subject -> Maybe String -> IO String
configuration s identifier = do
  let named field = map (\value -> (field, value))
      fields =
        named "CN" (maybeToList (commonName s))
          ++ named "O" (organizations s)
          ++ named "serialNumber" (maybeToList identifier)
      names =
        named "DNS" (dns s)
          ++ named "IP" (ips s)
          ++ named "URI" (uris s)
          ++ named "email" (emails s)
      limits = constraints (domains s)
      invalid v = null v || any isControl v
      alternatives = [(if null fields then "subjectAltName=critical," else "subjectAltName=") ++ "@names" | not (null names)]
      rights
        | null (usages s) = ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign"]
        | otherwise = ["basicConstraints=critical,CA:FALSE", "keyUsage=critical,digitalSignature", "extendedKeyUsage=" ++ intercalate "," (map (++ "Auth") (usages s))]
      section entries = zipWith (\i (k, v) -> entry (k ++ "." ++ show i) v) [1 :: Int ..] entries
  unless (all (`elem` ["server", "client"]) (usages s)) (fail "Invalid TLS certificate usage")
  when (null fields && null names) (fail "Certificate needs a subject or alternative names")
  when (any (invalid . snd) fields) (fail "Invalid certificate subject")
  when (any (\v -> invalid v || not (all isAscii v)) (map snd names ++ domains s) || any (null . snd) limits) (fail "Invalid certificate name or constraint")
  when (any (`elem` ["copy", "move"]) (emails s)) (fail "Expected a literal email address")
  pure . unlines $
    ["[req]", "distinguished_name=subject", "prompt=no", "[subject]"]
      ++ zipWith (\i (k, v) -> entry (show i ++ "." ++ k) v) [1 :: Int ..] fields
      ++ ["[cert]", "subjectKeyIdentifier=hash", "authorityKeyIdentifier=keyid:always"]
      ++ rights
      ++ alternatives
      ++ ["nameConstraints=critical,@limits" | not (null limits)]
      ++ ["[names]"]
      ++ section names
      ++ ["[limits]"]
      ++ section limits

issue :: Subject -> String -> Maybe (String, String) -> Maybe Int -> IO String
issue s key issuer days = withSystemTempDirectory "idr-issue" $ \dir -> do
  -- Different keys must have distinct CA names, including when the operator
  -- keeps the same common name across a rotation.
  identifier <-
    if null (usages s)
      then do
        public <- publicKey key
        Just . take 64 <$> openssl "name the CA" ["dgst", "-sha256", "-r"] public
      else pure Nothing
  contents <- configuration s identifier
  let config = dir </> "openssl.cnf"
      empty = identifier == Nothing && commonName s == Nothing && null (organizations s)
  withFile config WriteMode $ \h -> hSetEncoding h utf8 >> hPutStr h contents
  now <- getCurrentTime
  dates <- validity ((\d -> addUTCTime (fromIntegral d * nominalDay) now) <$> days) issuer
  authority <- maybe (pure []) (signing dir) issuer
  openssl
    "issue a certificate"
    ( ["req", "-x509", "-new", "-key", "/dev/stdin", "-passin", "pass:", "-utf8", "-config", config, "-extensions", "cert"]
        ++ (if empty then ["-subj", "/"] else [])
        ++ dates
        ++ authority
    )
    key

crossSign :: String -> (String, String) -> IO String
crossSign cert issuer = withSystemTempDirectory "idr-cross" $ \dir -> do
  end <- expiry cert
  dates <- validity (Just end) (Just issuer)
  authority <- signing dir issuer
  -- Keep the new CA's subject, public key and constraints, replacing its
  -- authority key identifier so clients can find the outgoing issuer.
  let extensions = dir </> "extensions"
  writeFile extensions "authorityKeyIdentifier=keyid:always\n"
  serial <- take 32 <$> openssl "generate a serial number" ["rand", "-hex", "16"] ""
  openssl "cross-sign a CA" (["x509", "-passin", "pass:", "-extfile", extensions, "-set_serial", "0x" ++ serial] ++ dates ++ authority) cert

verify :: String -> String -> String -> IO ()
verify cert chain trust = withSystemTempDirectory "idr-verify" $ \dir -> do
  let roots = dir </> "roots.pem"
      bundle = dir </> "chain.pem"
  writeFile roots trust
  writeFile bundle chain
  _ <- openssl "verify the certificate path" (["verify", "-partial_chain", "-check_ss_sig", "-trusted", roots] ++ if null chain then [] else ["-untrusted", bundle]) cert
  pure ()
