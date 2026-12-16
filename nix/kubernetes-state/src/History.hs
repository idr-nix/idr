{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module History (UIDs, Objects, Intent (..), objectID, publish, snapshotPrevious) where

import API
import Bootstrap (stateless)
import Control.Exception (fromException, throwIO)
import Control.Monad (forM, guard, unless, void, when)
import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC (..), hmac)
import Crypto.Random (getRandomBytes)
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_, toList)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Common.File (Durability (Durable), privateFile, readOptionalFile, write)
import IDR.Common.Log (describe, logLine, trySync)
import MAlonzo.Code.Foreign qualified as Kernel
import Plan
import Rollback
import Secrets (previewRollouts)
import System.FilePath ((</>))

type UIDs = Map.Map (Text, (Text, Text, Text)) Text

-- The live objects after an apply.
type Objects = Map.Map (Text, (Text, Text, Text)) Value

objectID :: Text -> Value -> (Text, (Text, Text, Text))
objectID ns v = (ns, identity v)

indexed :: Plan -> Objects
indexed plan = Map.fromList [(objectID (namespace s) d, d) | s <- scopes plan, d <- resources s]

-- Retain the shape of sensitive objects and their server-assigned identity.
-- Even literal Secret data is removed. A keyed digest takes the place of each
-- value, so that a rollback recognizes the value among today's files. It
-- never reads a path or slot from the previous generation.
receiptPlan :: (Value -> Value) -> UIDs -> Plan -> Plan -> IO Plan
receiptPlan digest ids plan loaded = do
  let actual = indexed loaded
  checked <- forM (scopes plan) $ \scope -> do
    docs <- forM (resources scope) $ \doc -> do
      let ident = objectID (namespace scope) doc
          secret = apiVersion doc == "v1" && kind doc == "Secret"
          keys = K.union (obj (field doc "data")) (obj (field doc "stringData"))
          placeholder = object ["__idrCredential" .= Null]
          redacted = if secret then put "data" (Object (fmap (const placeholder) keys)) (dropField "stringData" doc) else doc
      if secret || marker doc
        then case (Map.lookup ident ids, Map.lookup ident actual) of
          (Just known, Just doc') | not (T.null known) -> pure (modifyMetadata (put "uid" (String known)) (overlay (\v -> object ["__idrCredential" .= digest v]) redacted doc'))
          _ -> fail "Missing credential object identity"
        else pure doc
    pure scope {resources = docs}
  pure plan {scopes = checked}

-- Project only previously declared fields. Server defaults and keys managed
-- by other field managers must not become part of a rollback declaration.
project :: Value -> Value -> Value
project = overlay id

-- The template with what the function makes of the live value in the place of
-- each credential.
overlay :: (Value -> Value) -> Value -> Value -> Value
overlay f (Object o) live
  | K.member "__idrCredential" o = f live
  | otherwise = Object (K.mapWithKey (\k x -> overlay f x (field live k)) o)
overlay f template@(Array _) live = toJSON (zipWith (overlay f) (items template) (items live ++ repeat Null))
overlay _ x _ = x

-- The template with its credentials looked up by their digests.
recover :: Map.Map Value Value -> Value -> Maybe Value
recover held (Object o)
  | Just digest <- K.lookup "__idrCredential" o = Map.lookup digest held
  | otherwise = Object <$> traverse (recover held) o
recover held (Array a) = Array <$> traverse (recover held) a
recover _ x = Just x

-- Check today's delegation without altering the signed previous template.
currentGuard :: Plan -> Scope -> Scope
currentGuard current old = case [s | s <- scopes current, namespace s == namespace old] of
  [s] -> old {probe = probe s}
  _ -> old

-- What a rollback restores: the namespaces that the current declaration
-- keeps, and in them the objects that it keeps or that a run may stop and
-- remove. A run changes no other object, and bootstrap withdraws the rights
-- for what the declaration drops.
retained :: Plan -> Plan -> Plan
retained current previous =
  previous {scopes = [s {resources = filter (kept s) (resources s)} | s <- scopes previous, namespace s `Set.member` namespaces]}
  where
    namespaces = Set.fromList (map namespace (scopes current))
    declared = Set.fromList [objectID (namespace s) d | s <- scopes current, d <- resources s]
    removable = Set.fromList [(fst (T.breakOnEnd "/" version), k) | (version, k, _) <- stateless]
    kept s d =
      let (group, k, _) = identity d
       in objectID (namespace s) d `Set.member` declared || (not (T.null (namespace s)) && (group, k) `Set.member` removable)

-- Each publisher seals its own copy of the last successful declaration.
data Receipt = Receipt
  { lastPlan :: Plan,
    disposition :: Value -> Value -> Bool -> Point,
    fromFiles :: Value -> Maybe Value
  }

-- A replica may already have applied this release. Matching credentials
-- alone do not suffice. An apply must leave even field ownership untouched.
alreadyApplied :: API -> Text -> Text -> Value -> Value -> IO Bool
alreadyApplied api manager path live desired = do
  let query = "?fieldValidation=Strict&fieldManager=" <> manager <> "&force=true&dryRun=All"
      body = atVersion live (annotate "idr.io/state" manager desired)
  (status, preview) <- request api Apply (path <> query) body
  pure (status == 200 && preview == live)

-- A previous certificate that has expired since is captured too. The
-- rollback leaves it out and keeps the current one. An object that a run
-- withdrew before it was interrupted stays out. A lost value prevents
-- rollback of the whole declaration, but every identity is still checked.
snapshotPrevious :: API -> Plan -> Receipt -> IO (Maybe Plan)
snapshotPrevious api current receipt = do
  render <- previewRollouts api current
  let previous = lastPlan receipt
      restorable = retained current previous
      declared = indexed current
  saved <- forM (scopes restorable) $ \scope -> do
    when (any (not . T.null . uid) (resources scope)) (verifyScope api (owner previous) (currentGuard current scope))
    docs <- forM (resources scope) $ \doc ->
      if T.null (uid doc)
        then pure (Just [doc])
        else do
          root <- collection api (namespace scope) (apiVersion doc) (kind doc)
          let path = root <> "/" <> name doc
              target = Map.lookup (objectID (namespace scope) doc) declared
              deleted v = field (metadata v) "deletionTimestamp" /= Null
          lookupObject api path >>= \case
            found | isNothing target && maybe True deleted found -> pure (Just [])
            Nothing -> fail ("Missing credential object: " ++ described scope doc)
            Just live -> do
              unless
                ( uid live == uid doc
                    && annotation live "idr.io/state" == owner previous
                    && not (deleted live)
                    && null (items (field (metadata live) "ownerReferences"))
                )
                (fail ("Credential ownership changed: " ++ described scope doc))
              let restored = project doc live
                  decide = disposition receipt doc restored
              when (kind doc == "Secret" && txt restored ["type"] == "kubernetes.io/tls") (void (pairedTLS (name doc) (obj (field restored "data"))))
              point <- case (decide False, target) of
                (Unknown, Just desired)
                  | apiVersion desired == apiVersion doc && project doc desired == restored -> do
                      stamped <- render (namespace scope) desired
                      decide <$> alreadyApplied api (owner previous) path live stamped
                (result, _) -> pure result
              case point of
                Standing -> pure (Just [restored])
                Former -> pure ((: []) <$> fromFiles receipt doc)
                Lost -> pure Nothing
                Unknown -> fail ("Another writer changed the credentials of " ++ described scope doc)
    pure ((\kept -> scope {resources = concat kept}) <$> sequence docs)
  pure ((\kept -> restorable {scopes = kept}) <$> sequence saved)

described :: Scope -> Value -> String
described scope doc = T.unpack (kind doc <> "/" <> name doc <> " in " <> namespace scope)

-- How a run treats the last successful declaration. A deployment's repair
-- applies only that declaration again, without waiting or rolling back.
data Intent = IfChanged | Always | Repair deriving (Eq)

-- A failed switch leaves the last success intact. A later successful apply
-- replaces the comparison point, even when its content has run before.
-- Returns the run's outcome: "applied", "unchanged", or "skipped" for a
-- repair of a declaration that has not succeeded. The action after the run
-- tells whether a failed run has written to the cluster.
publish :: FilePath -> Intent -> (String, String) -> Bool -> Plan -> Plan -> [Value] -> (Receipt -> IO (Maybe Plan)) -> (UIDs -> IO UIDs) -> IO Bool -> (Plan -> IO Objects) -> IO Text
publish root intent target wait plan loaded held snapshotOld run wrote restore = do
  let state = root </> "applied.json"
      keyFile = root </> "key"
      save path bytes = do
        destination <- privateFile path
        write Durable (Just 0o600) destination bytes
  previous <- readOptionalFile state
  (lastDigest, prior) <- case previous of
    Nothing -> pure (Null, Nothing)
    Just bytes -> case decodeStrict' bytes of
      Just v | field v "version" == Number 2 -> case (field v "digest", fromJSON (field v "plan"), fromJSON (field v "seal"), fromJSON (field v "written")) of
        (lastApplied@(String _), Success old, Success sealed, Success written) -> pure (lastApplied, if field v "target" == toJSON target && owner old == owner plan then Just (old, sealed, fromMaybe Map.empty written) else Nothing)
        _ -> fail "Invalid Kubernetes state receipt"
      _ -> fail "Unknown Kubernetes state receipt"
  key <-
    readOptionalFile keyFile >>= \case
      Nothing | previous == Nothing -> do
        fresh <- getRandomBytes 32
        save keyFile fresh
        pure fresh
      Just k | B.length k == 32 -> pure k
      _ -> fail "Missing or invalid host state key"
  let sign value = String . T.pack . show . hmacGetDigest $ (hmac key (BL.toStrict (encode value)) :: HMAC SHA256)
      digest = sign (target, wait, loaded)
      seal shape doc = sign (target, shape, modifyMetadata (dropField "uid") doc)
      -- A seal for each object with credentials, by its UID, so that a
      -- rollback verifies those that it keeps. It binds the UID and public
      -- template as well as the submitted values.
      seals :: Plan -> Plan -> Map.Map Text Value
      seals template actual =
        Map.fromList
          [ (uid shape, seal shape doc)
          | (ident, shape) <- Map.toList (indexed template),
            not (T.null (uid shape)),
            Just doc <- [Map.lookup ident (indexed actual)]
          ]
      values = Map.fromList [(sign v, v) | v <- held ++ concat [toList (obj (field d "data")) | s <- scopes loaded, d <- resources s, apiVersion d == "v1", kind d == "Secret"]]
      -- The object with its sealed credentials, if today's files hold them.
      sealedObject expected shape = do
        doc <- recover values shape
        doc <$ guard (Map.lookup (uid shape) expected == Just (seal shape doc))
      -- What a rollback may do with an object of the receipt that has these
      -- credentials in the cluster.
      judge expected written shape doc applied =
        let own = seal shape doc
         in Kernel.point (Map.lookup (uid shape) expected == Just own) (applied || own `elem` Map.findWithDefault [] (uid shape) written) (isJust (sealedObject expected shape))
      -- What a rollback of this run restores. Nothing if a value of the last
      -- successful run is gone from the cluster and from this machine.
      capture (template, expected, written) = do
        outcome <- trySync (snapshotOld (Receipt template (judge expected written) (sealedObject expected)))
        case outcome of
          Left failure | Just stop <- fromException failure -> throwIO (stop :: Stopped)
          Left failure -> logLine (describe failure) >> unverified
          Right old -> pure old
      unverified = fail "Cannot verify the previous credentials for rollback. Recover ownership and valid credentials or explicitly apply a known-good declaration without wait."
      -- The objects of the receipt with credentials, as this run applies them.
      declared = indexed loaded
      applying template = [(shape, project shape doc) | (ident, shape) <- Map.toList (indexed template), not (T.null (uid shape)), Just doc <- [Map.lookup ident declared]]
      -- Whether the next run can still roll back if this one leaves its
      -- credentials in the cluster.
      resumable (template, expected, _) = and [Kernel.restores (judge expected Map.empty shape doc True) | (shape, doc) <- applying template]
      -- Before its first write, a run records the credentials that it brings,
      -- so that the next one tells them from those of another writer, also
      -- after a crash.
      announce (template, expected, written) = do
        let new = Map.fromList [(uid shape, [own]) | (shape, doc) <- applying template, let own = seal shape doc, Map.lookup (uid shape) expected /= Just own, own `notElem` Map.findWithDefault [] (uid shape) written]
        unless (Map.null new) (record lastDigest template expected (Map.unionWith (++) new written))
      guarded old = old {scopes = map (currentGuard plan) (scopes old)}
      record :: Value -> Plan -> Map.Map Text Value -> Map.Map Text [Value] -> IO ()
      record applied template sealed written = save state (BL.toStrict (encode (object ["version" .= (2 :: Int), "target" .= target, "digest" .= applied, "plan" .= template, "seal" .= sealed, "written" .= written])))
      succeed ids = do
        template <- receiptPlan sign ids plan loaded
        record digest template (seals template loaded) Map.empty
      -- Where the rollback kept the current certificate in place of an
      -- expired one, the receipt seals the certificate that this run or an
      -- unfinished one before it applied, so that the next run can verify it.
      -- A credential that somebody else wrote there stays unsealed.
      reseal (template, expected, written) old live = do
        let shapes = indexed template
            adopt ns doc = fromMaybe doc $ do
              let ident = objectID ns doc
              shape <- Map.lookup ident shapes
              kept <- project shape <$> Map.lookup ident live
              let applied = project shape <$> Map.lookup ident declared
              kept <$ guard (Just kept == applied || seal shape kept `elem` Map.findWithDefault [] (uid shape) written)
            sealed = Map.union (seals template old {scopes = [s {resources = map (adopt (namespace s)) (resources s)} | s <- scopes old]}) expected
        record lastDigest template sealed Map.empty
  case intent of
    IfChanged | digest == lastDigest -> "unchanged" <$ logLine "Kubernetes declaration unchanged"
    -- A declaration that has not succeeded, such as one whose run waits for
    -- bootstrap, is left to its own run, which with wait also waits and
    -- rolls back. A repair would replace credentials that the receipt seals.
    Repair | digest /= lastDigest -> "skipped" <$ logLine "Skipping the repair of a declaration that has not succeeded. The main unit applies it"
    Repair -> do
      ids <- run Map.empty
      -- A repair may give the declaration's objects new identities.
      succeed ids
      "applied" <$ logLine "Kubernetes resources applied"
    _ -> do
      backup <- case prior of
        Just stored | wait -> do
          restorable <- capture stored
          when (isNothing restorable) (logLine "This machine no longer holds the credentials of the last successful declaration. This run cannot roll back")
          pure ((,) stored <$> restorable)
        _ -> pure Nothing
      for_ prior announce
      -- The receipt still pins every credential object's identity even
      -- when one expired previous value prevents a rollback.
      let pins = case prior of
            Just (template, _, _) | wait -> Map.filter (not . T.null) (Map.map uid (indexed template))
            _ -> Map.empty
      trySync (run pins) >>= \case
        Right ids -> do
          succeed ids
          "applied" <$ logLine "Kubernetes resources applied"
        Left failure -> do
          -- A run that stopped for bootstrap before its first write has
          -- nothing to roll back.
          written <- wrote
          let stopped = fromException failure
              unprepared = case stopped of
                Just (Unprepared _) -> True
                _ -> False
              -- A rollout that waits for images stays, provided that the
              -- repetition of the run can still restore the sealed
              -- credentials.
              continued = case stopped of
                Just (Importing _) -> maybe True (resumable . fst) backup
                _ -> False
          when (wait && not continued && (written || not unprepared)) $ case backup of
            Nothing -> logLine "No previous declaration to restore for this target. Inspect partial changes."
            Just (stored, old) -> do
              logLine "Attempting the last successful Kubernetes declaration"
              tried <- trySync (restore (guarded old))
              case tried of
                Left problem -> logLine ("Rollback failed. Recovery required. " ++ describe problem)
                Right live -> do
                  logLine "Previous Kubernetes objects reapplied"
                  reseal stored old live
          case stopped of
            Just stop@(Importing _) | not continued -> fail (show stop ++ ". This release replaces credentials that no file of this machine keeps, so it cannot wait for the images in the background. Import them first, or declare the previous values with previousOf before a release changes them")
            _ -> throwIO failure
