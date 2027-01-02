{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Reconcile a complete issuer tree before publishing any SOPS file. Parents
-- sign on the way down. On the way up each issuer learns how long credentials
-- issued under it must remain verifiable, even after their declarations go away.
module Main where

import Control.Exception (catch)
import Control.Monad (forM, unless, when)
import Crypto.Hash (Digest, SHA256, hashlazy)
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy.Char8 qualified as B
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust, isNothing, maybeToList)
import Data.Time
import GHC.Generics (Generic)
import OpenSSL qualified as SSL
import System.Exit (die)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (ioeGetErrorString, isUserError)

type Ref = String

type Fields = Map String Value

type Pair = (String, String) -- certificate and private key

data Input = Input
  { certificates :: Map Ref Spec,
    selected :: [Ref],
    files :: Map FilePath Fields,
    force :: Bool,
    initialize :: Bool,
    -- What the run that this one follows has replaced, for lab files: here
    -- it is due whatever its date, with its key if that run rotated the key.
    follow :: Map Ref String
  }
  deriving (Generic, FromJSON)

data Rotation = Rotation {interval :: Maybe Integer} deriving (Generic, FromJSON)

data Spec = Spec
  { name :: String,
    sopsFile :: FilePath,
    ca :: Bool,
    issuer :: Maybe Ref,
    subject :: SSL.Subject,
    validDays :: Maybe Int,
    renewAfter :: Integer,
    rotate :: Maybe Rotation,
    next :: Bool,
    blocked :: [String],
    crossCertificates :: Maybe Int,
    retainFor :: Maybe Integer,
    issuerRetention :: Maybe Integer
  }

instance FromJSON Spec where
  parseJSON = withObject "certificate" $ \o -> do
    san <- o .: "subjectAltNames"
    profile <-
      SSL.Subject
        <$> o .:? "commonName"
        <*> o .: "organizations"
        <*> san .: "dns"
        <*> san .: "ips"
        <*> san .: "uris"
        <*> san .: "emails"
        <*> o .:? "domains" .!= []
        <*> o .:? "usages" .!= []
    authority <- o .: "ca"
    unless (authority == null profile.usages) (fail "invalid certificate usages")
    Spec
      <$> o .: "name"
      <*> o .: "sopsFile"
      <*> pure authority
      <*> o .:? "issuer"
      <*> pure profile
      <*> o .:? "validDays"
      <*> o .: "renewAfter"
      <*> o .:? "rotate"
      <*> o .: "next"
      <*> o .: "blocked"
      <*> o .:? "crossCertificates"
      <*> o .:? "retainFor"
      <*> o .:? "issuerRetention"

-- Only public values go in this record. A bridge is the successor signed
-- once by its predecessor, so no retired signing keys are needed.
data Retired = Retired {pem :: String, keepUntil :: Maybe UTCTime}
  deriving (Generic, FromJSON, ToJSON)

data Bridge = Bridge {certificate :: String, changedKey :: Bool}
  deriving (Generic, FromJSON, ToJSON)

data History = History
  { version :: Int,
    policy :: String,
    parent :: Maybe String,
    fingerprint :: String,
    through :: Maybe UTCTime,
    localRetention :: Maybe Integer,
    previous :: [Retired],
    bridges :: [Bridge]
  }
  deriving (Generic, FromJSON, ToJSON)

data Patch = Patch {file :: FilePath, updates :: Fields, dropFields :: [String]}

instance ToJSON Patch where
  toJSON p = object ["file" .= p.file, "updates" .= p.updates, "drop" .= p.dropFields]

data Active = Active
  { pair :: Pair,
    successor :: Maybe Pair,
    issued :: UTCTime,
    keyDate :: Maybe UTCTime,
    history :: History,
    reset :: Bool
  }

data Authority = Authority
  { signing :: Pair,
    anchor :: String,
    path :: String,
    emergency :: Bool
  }

digest :: (ToJSON a) => a -> String
digest v = show (hashlazy (encode v) :: Digest SHA256)

-- Hash public fields with an explicit order. Schedule and retention edits
-- do not change a certificate's subject or its signature.
declaration :: Spec -> String
declaration s =
  let p = s.subject
   in digest
        (s.ca, s.issuer, s.validDays, p.commonName, p.organizations, p.dns, p.ips, p.uris, p.emails, p.domains, p.usages)

readField :: (FromJSON a) => Fields -> String -> IO (Maybe a)
readField fields field = case M.lookup field fields of
  Nothing -> pure Nothing
  Just v -> maybe (fail ("invalid field " ++ field)) (pure . Just) (parseMaybe parseJSON v)

load :: Spec -> Fields -> IO (Maybe Active)
load s fields = do
  let field k = readField fields (s.name ++ k)
      certKey = if s.ca then "_ca_cert_unencrypted" else "_leaf"
      privateKey = if s.ca then "_ca_key" else "_cert_key"
      checked c k = SSL.checkPair c k >> pure (c, k)
  date <- field "_issue_date_unencrypted"
  cert <- field certKey
  key <- field privateKey
  saved <- field "_pki_unencrypted"
  keyStamp <- field "_key_date_unencrypted"
  later <-
    if not s.ca
      then pure Nothing
      else do
        flag <- field "_next_ca_prepared_unencrypted"
        c <- field "_next_ca_cert_unencrypted"
        k <- field "_next_ca_key"
        case (flag, c, k) of
          (Just True, Just a, Just b) -> Just <$> checked a b
          (Nothing, Nothing, Nothing) -> pure Nothing
          _ -> fail "incomplete or unowned prepared authority"
  case (date, cert, key) of
    (Nothing, Nothing, Nothing)
      | isNothing saved && isNothing later && isNothing keyStamp -> pure Nothing
    (Just issuedAt, Just c, Just k) -> do
      when (maybe False ((== k) . snd) later) (fail "the prepared key is already active")
      credentials <- checked c k
      h <- case saved of
        Just existing | existing.version == 1 && existing.fingerprint == digest c -> pure existing
        -- A root issued before the general hierarchy had only name constraints.
        Nothing | s.ca && isNothing s.issuer -> do
          constraints <- field "_domains_unencrypted"
          let original = s {subject = SSL.Subject Nothing [] [] [] [] [] (fromMaybe [] constraints) [], validDays = Nothing}
          pure (History 1 (declaration original) Nothing (digest c) Nothing Nothing [] [])
        _ -> fail "unknown PKI metadata or certificate does not match its recorded fingerprint"
      pure (Just (Active credentials later issuedAt keyStamp h False))
    _ -> fail "incomplete certificate data, restore the SOPS file"

-- A declaration change renews the certificate. Only the key's independent
-- deadline or an emergency replaces the key.
reconcile :: UTCTime -> Input -> Ref -> Spec -> Maybe Authority -> Maybe Active -> IO Active
reconcile now input ref s authority old = do
  let prior = history <$> old
      issuerPair = signing <$> authority
      signedBy = digest . fst <$> issuerPair
      altered = maybe False (\h -> h.parent /= signedBy || h.policy /= declaration s) prior
      targeted = ref `elem` input.selected && not input.initialize
      emergencyParent = maybe False emergency authority
      forced = (targeted && input.force) || emergencyParent
      due start seconds = addUTCTime (fromInteger seconds) start <= now
      age = 86400 * s.renewAfter
      prepare = s.next && isNothing (old >>= successor)
      followed = M.lookup ref input.follow
      eligible a r = followed == Just "rotate" || due (fromMaybe a.issued a.keyDate) (fromMaybe age r.interval)
      replace =
        isJust old
          && isJust s.rotate
          && (forced || (targeted && not prepare && fromMaybe False (eligible <$> old <*> s.rotate)))
      rotateKey = replace && null s.blocked
      resetTrust = emergencyParent || (forced && rotateKey)
      make = SSL.issue s.subject
      sign key = make key issuerPair s.validDays
      oldNext = old >>= successor
      nextWanted = s.next || (input.initialize && isJust oldNext)
  when (forced && isNothing s.rotate && isJust old) $
    hPutStrLn stderr ("Keeping the pinned private key for " ++ ref ++ " (rotate = null).")
  when (replace && not (null s.blocked)) $
    (if forced then fail else hPutStrLn stderr) ("Cannot rotate " ++ ref ++ ": " ++ unwords s.blocked)
  expiry <- traverse (SSL.expiry . fst . pair) old
  let renew a end =
        targeted
          && (not s.ca || isJust s.validDays)
          && (isJust followed || due a.issued age || now >= addUTCTime (diffUTCTime end a.issued * 2 / 3) a.issued)
      outdated = fromMaybe False (renew <$> old <*> expiry)
      refresh = isNothing old || rotateKey || resetTrust || outdated || (altered && not input.initialize)
  when (input.initialize && altered) (fail "the issuer or declaration changed; run idr-update-certs")
  current <- case (old, oldNext) of
    (_, Just (c, k)) | rotateKey && not forced -> do
      expires <- SSL.expiry c
      if altered || expires <= addUTCTime nominalDay now
        then (,k) <$> sign k
        else pure (c, k)
    (Just a, _) | not refresh -> pure a.pair
    _ -> do
      k <- case old of
        Just a | not rotateKey -> pure (snd a.pair)
        _ -> SSL.newKey
      (,k) <$> sign k
  future <-
    if not nextWanted
      then pure Nothing
      else
        Just <$> case oldNext of
          Just p
            | not rotateKey && not resetTrust ->
                if altered then (,snd p) <$> sign (snd p) else pure p
          _ -> do
            k <- SSL.newKey
            (,k) <$> sign k
  let retired = maybe False ((/= fst current) . fst . pair) old
      -- Locally issued certificates are absent from the operator's tree.
      -- A shorter policy cannot shorten credentials already in service.
      localLifetime = max s.issuerRetention (prior >>= localRetention)
      previousRoots = maybe [] previous prior
      keep r = maybe True (> now) r.keepUntil
      retire a =
        Retired
          (fst a.pair)
          ( fmap
              ( \n ->
                  max
                    (addUTCTime (fromInteger (max n (fromMaybe 0 localLifetime))) now)
                    (fromMaybe now a.history.through)
              )
              s.retainFor
          )
      retiredRoots
        | resetTrust || not s.ca = []
        | otherwise = filter keep ([retire a | a <- maybeToList old, retired] ++ previousRoots)
      limit xs = maybe xs (`generations` xs) s.crossCertificates
  links <-
    if resetTrust || not s.ca || s.crossCertificates == Just 0
      then pure []
      else do
        older <- liveBridges now (maybe [] bridges prior)
        case old of
          Just a | retired && maybe False (> now) expiry -> do
            -- A verifier also identifies an issuer by its distinguished
            -- name. Renaming an authority needs a bridge even with a pinned key.
            renamed <- (/=) <$> SSL.subjectName (fst current) <*> SSL.subjectName (fst a.pair)
            if renamed || rotateKey
              then do
                bridge <- SSL.crossSign (fst current) a.pair
                SSL.verify bridge "" (fst a.pair)
                pure (limit (Bridge bridge rotateKey : older))
              else pure (limit older)
          _ -> pure (limit older)
  let recorded =
        History
          1
          (declaration s)
          signedBy
          (digest (fst current))
          (if retired then Nothing else prior >>= through)
          (if retired then s.issuerRetention else localLifetime)
          retiredRoots
          links
      since = case old of
        Just a | not refresh && not prepare -> a.issued
        _ -> now
      keyTime = case old of
        Just a | refresh && not rotateKey -> Just (fromMaybe a.issued a.keyDate)
        Just a | not rotateKey && not prepare -> a.keyDate
        _ -> Nothing
  pure (Active current future since keyTime recorded resetTrust)

-- A rename keeps the same key generation. It must not evict the
-- cross-certificate that a verifier still using the preceding key needs.
generations :: Int -> [Bridge] -> [Bridge]
generations _ [] = []
generations n (b : bs)
  | not b.changedKey = b : generations n bs
  | n > 0 = b : generations (n - 1) bs
  | otherwise = []

-- Every subsequent link needs the preceding one, so an expired link
-- truncates the path even for unlimited cross-signing.
liveBridges :: UTCTime -> [Bridge] -> IO [Bridge]
liveBridges _ [] = pure []
liveBridges now (c : cs) = do
  end <- SSL.expiry c.certificate
  if end <= now then pure [] else (c :) <$> liveBridges now cs

outputs :: Spec -> Active -> String -> Fields -> Patch
outputs s a chain saved = Patch s.sopsFile changed removed
  where
    (cert, key) = a.pair
    trust = concat (nub (cert : map fst (maybeToList a.successor) ++ map pem a.history.previous))
    -- Keep equivalent offsets from earlier issuers byte-for-byte.
    stamp k t =
      ( k,
        case M.lookup (s.name ++ k) saved of
          Just v | parseMaybe parseJSON v == Just (t :: UTCTime) -> v
          _ -> toJSON t
      )
    always =
      [stamp "_issue_date_unencrypted" a.issued, ("_pki_unencrypted", toJSON a.history)]
        ++ [stamp "_key_date_unencrypted" d | d <- maybeToList a.keyDate]
        ++ [("_force_unencrypted", toJSON (digest cert)) | a.reset]
    material
      | s.ca =
          [ ("_ca_key", toJSON key),
            ("_ca_cert_unencrypted", toJSON cert),
            ("_domains_unencrypted", toJSON s.subject.domains),
            ("_chain_unencrypted", toJSON chain),
            ("_trust_unencrypted", toJSON trust)
          ]
            ++ case a.successor of
              Nothing -> []
              Just (c, k) ->
                [ ("_next_ca_key", toJSON k),
                  ("_next_ca_cert_unencrypted", toJSON c),
                  ("_next_ca_prepared_unencrypted", Bool True)
                ]
      | otherwise =
          [ ("_cert_key", toJSON key),
            ("_leaf", toJSON cert),
            ("_cert", toJSON chain),
            ("_domains_unencrypted", toJSON s.subject.dns),
            ("_cert_pem", toJSON (chain ++ key))
          ]
    fields = M.fromList [(s.name ++ k, v) | (k, v) <- always ++ material]
    changed = M.differenceWith (\v old -> if old == v then Nothing else Just v) fields saved
    removed =
      filter
        (`M.member` saved)
        ( map
            (s.name ++)
            ( ["_key_date_unencrypted" | isNothing a.keyDate]
                ++ [k | s.ca && isNothing a.successor, k <- ["_next_ca_key", "_next_ca_cert_unencrypted", "_next_ca_prepared_unencrypted"]]
            )
        )

tree :: UTCTime -> Input -> Map Ref [Ref] -> Maybe Authority -> Ref -> IO (Maybe UTCTime, [Patch])
tree now input children authority ref = do
  let s = input.certificates M.! ref
      fields = input.files M.! s.sopsFile
  old <- load s fields
  active <- reconcile now input ref s authority old
  let c = fst active.pair
      root = maybe c anchor authority
      above = maybe "" path authority
      links = concatMap certificate active.history.bridges
      -- Keep the presentation path linear. Some TLS clients select
      -- the first matching issuer and cannot backtrack to an alternative.
      chain = c ++ if isNothing authority then links else above
      signer = case authority of
        Nothing -> Authority active.pair c links active.reset
        Just _ -> Authority active.pair root (c ++ above) active.reset
  when (isJust authority) (SSL.verify c above root)
  results <- forM (M.findWithDefault [] ref children) (tree now input children (Just signer))
  lifetime <-
    if s.ca
      then pure (maximum (active.history.through : map fst results))
      else Just <$> SSL.expiry c
  let updated = active {history = active.history {through = lifetime}}
  pure (lifetime, outputs s updated chain fields : concatMap snd results)

run :: Input -> IO [Patch]
run input = do
  now <- getCurrentTime
  let specs = input.certificates
      roots = M.keys (M.filter (isNothing . issuer) specs)
      children = M.fromListWith (++) [(parentRef, [ref]) | (ref, s) <- M.toList specs, parentRef <- maybeToList s.issuer]
      visit ref = ref : concatMap visit (M.findWithDefault [] ref children)
      merge a b = Patch a.file (M.union a.updates b.updates) (a.dropFields ++ b.dropFields)
  unless
    ( length (concatMap visit roots) == M.size specs
        && all (\i -> maybe False ca (M.lookup i specs)) (M.keys children)
        && all (\s -> M.member s.sopsFile input.files && (s.ca || isJust s.issuer)) (M.elems specs)
    )
    (fail "incomplete or cyclic certificate hierarchy")
  forest <- forM roots (tree now input children Nothing)
  let filesByName = M.fromListWith merge [(p.file, p) | p <- concatMap snd forest]
  pure [p | p <- M.elems filesByName, not (M.null p.updates && null p.dropFields)]

main :: IO ()
main = reconcileInput `catch` report
  where
    reconcileInput = do
      raw <- B.getContents
      input <- maybe (fail "invalid private PKI plan") pure (decode raw)
      run input >>= B.putStrLn . encode
    report e = die (if isUserError e then ioeGetErrorString e else "could not process private certificate material")
