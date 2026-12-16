{-# LANGUAGE OverloadedStrings #-}

-- The declaration that a mesh service's instances follow: as root on the
-- host, `note` records when this instance first saw each of its declarations
-- and proposes it as the service's shared value when it is newer than the
-- stored one; in the workload, `check` tells whether the stored declaration
-- is this instance's own. The kernel decides; see Kernel.agda.
--
-- A declaration is its file and the content of its secrets. Root reads the
-- secrets, and gives the workload this instance's declaration, so that
-- `check` needs no secret.
module IDR.Mesh.Declaration.Run (record, note, check, seal) where

import Control.Concurrent (threadDelay)
import Control.Exception (onException)
import Control.Monad (forM, forM_, unless, when)
import Crypto.Error (throwCryptoErrorIO)
import Crypto.Hash (SHA256 (..), hashWith)
import Crypto.KDF.Argon2 qualified as Argon2
import Data.Aeson
import Data.Aeson.Types (Pair, Parser, parseMaybe)
import Data.ByteArray (convert)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import IDR.Common.File (Durability (..), handOff, private, privateFile, readOptionalFile, readRegularFile, removeIfExists, write)
import IDR.Common.Log (describe, logLine, trySync)
import IDR.Common.MeshValue (Proposal (Proposal), Revision, Stored (Stored), otherVersion, thisVersion)
import IDR.Common.Process (filterBytes)
import IDR.Common.State (Held (..), encodeState, readHeld, readJson)
import IDR.Mesh.Declaration.Types qualified as T
import MAlonzo.Code.IDR.Mesh.Declaration.Foreign qualified as Kernel
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files (setFileMode)

-- What note does, written by the service's module.
data Settings = Settings
  { -- The workload's unit, and the command that tells whether it runs.
    unit :: String,
    systemctl :: FilePath,
    -- A directory of root's on the proposals' filesystem, to write them in first.
    drafts :: FilePath,
    declarations :: [Entry]
  }

instance FromJSON Settings where
  parseJSON = withObject "declaration settings" $ \o ->
    Settings <$> o .: "unit" <*> o .: "systemctl" <*> o .: "drafts" <*> o .: "declarations"

data Entry = Entry
  { name :: Text,
    -- What is declared: its content and that of its secrets is the
    -- declaration.
    file :: FilePath,
    secrets :: [FilePath],
    -- Whether the shared value carries the file's content too.
    share :: Bool,
    -- When this instance first saw it, kept across boots.
    recordFile :: FilePath,
    -- This instance's declaration, for the workload.
    own :: FilePath,
    -- The shared value as the mesh stores it for the service's instances.
    current :: FilePath,
    -- Where root proposes the value; the mesh's agent takes it from there.
    proposal :: FilePath
  }

instance FromJSON Entry where
  parseJSON = withObject "declaration" $ \o ->
    Entry <$> o .: "name" <*> o .: "file" <*> o .: "secrets" <*> o .: "share" <*> o .: "record" <*> o .: "own" <*> o .: "current" <*> o .: "proposal"

-- A declaration: the SHA-256 of its file, and with secrets, a digest of
-- their content.
data Declaration = Declaration {digest :: Text, sealed :: Maybe Text}
  deriving (Eq)

declarationPairs :: Declaration -> [Pair]
declarationPairs d = ("declaration" .= digest d) : maybe [] (\s -> ["secrets" .= s]) (sealed d)

parseDeclaration :: Object -> Parser Declaration
parseDeclaration o = Declaration <$> o .: "declaration" <*> o .:? "secrets"

-- A declaration, and when an instance first saw it, in seconds since the
-- epoch: the record, and the shared value, which also carries the content of
-- a shared declaration.
data Noted = Noted {declared :: Declaration, since :: Integer, content :: Maybe Value}

instance FromJSON Noted where
  parseJSON = withObject "noted declaration" $ \o -> Noted <$> parseDeclaration o <*> o .: "since" <*> o .:? "content"

instance ToJSON Noted where
  toJSON n = object (declarationPairs (declared n) ++ ["since" .= since n] ++ maybe [] (\c -> ["content" .= c]) (content n))

recordVersion :: Int
recordVersion = 1

ownVersion :: Int
ownVersion = 1

digestOf :: FilePath -> IO Text
digestOf path = T.pack . show . hashWith SHA256 <$> readRegularFile path

-- The shared value carries the digest of the secrets to every instance, and
-- to the peers that read it: Argon2id makes a guessed secret slow to test,
-- with the file's own digest as the salt.
declarationOf :: FilePath -> [FilePath] -> IO Declaration
declarationOf source credentials = do
  content <- readRegularFile source
  let fileDigest = hashWith SHA256 content
  sealed' <- case credentials of
    [] -> pure Nothing
    paths -> do
      contents <- mapM readRegularFile paths
      let framed = BL.toStrict (B.toLazyByteString (foldMap (\c -> B.int64BE (fromIntegral (BS.length c)) <> B.byteString c) contents))
          options = Argon2.Options {Argon2.iterations = 3, Argon2.memory = 65536, Argon2.parallelism = 1, Argon2.variant = Argon2.Argon2id, Argon2.version = Argon2.Version13}
      tag <- throwCryptoErrorIO (Argon2.hash options framed (convert fileDigest :: ByteString) 32)
      pure (Just (TE.decodeLatin1 (convertToBase Base16 (tag :: ByteString))))
  pure (Declaration (T.pack (show fileDigest)) sealed')

-- A unit with private credentials can check the declaration it actually
-- loaded, even while the machine records a rotation for its next start.
seal :: FilePath -> FilePath -> [FilePath] -> IO ()
seal target source credentials = do
  mine <- declarationOf source credentials
  publish target mine

publish :: FilePath -> Declaration -> IO ()
publish target mine = do
  published <- privateFile target
  write Atomic (Just 0o644) published (encodeState ownVersion (object (declarationPairs mine)))

-- Records the declaration and gives it to the workload. Without a record, the
-- workload has none, rather than one that may be older.
settle :: Entry -> IO Noted
settle entry =
  flip onException (removeIfExists (own entry)) $ do
    mine <- declarationOf (file entry) (secrets entry)
    noted <- ownNote entry mine
    publish (own entry) mine
    pure noted

-- The stored value as the kernel sees it, with the revision that a proposal
-- replaces. A file of another version, or none that parses, counts as no
-- value: its revision is not known.
observe :: Declaration -> Maybe ByteString -> (T.Stored, Maybe Revision)
observe mine raw = case raw of
  Just bytes
    | not (otherVersion bytes),
      Right (Stored revision' value') <- eitherDecodeStrict' bytes ->
        case fromJSON value' of
          Success n
            | declared n == mine -> (T.Own, Just revision')
            | otherwise -> (T.Other (since n), Just revision')
          Error _ -> (T.Damaged, Just revision')
  _ -> (T.Absent, Nothing)

-- Records when this instance first saw each declaration, as soon as the
-- machine has it, also while the workload does not run or waits to start:
-- recorded only then, it would count as newer than one that another machine
-- got meanwhile.
record :: FilePath -> IO ()
record path = do
  settings <- either fail pure . eitherDecodeStrict' =<< readRegularFile path
  forM_ (declarations settings) settle

-- Each declaration in turn; fails once all have had their turn if any could
-- not be settled, so that systemd runs it again. It is proposed only while
-- the workload runs: the mesh updates the stored values that it reads only
-- then.
note :: FilePath -> IO ()
note path = do
  settings <- either fail pure . eitherDecodeStrict' =<< readRegularFile path
  stage <- private (drafts settings)
  (status, _, _) <- filterBytes (systemctl settings) ["is-active", "--quiet", unit settings ++ ".service"] ""
  let running = status == ExitSuccess
  unless running $ logLine (unit settings ++ " does not run: its declarations are proposed once it starts")
  results <- forM (declarations settings) $ \entry -> do
    outcome <- trySync $ do
      settled <- settle entry
      shared <- if share entry then Just <$> readJson (file entry) else pure Nothing
      let noted = settled {content = shared}
      when running (decideOn stage entry (declared noted) noted (3 :: Int))
    either (\err -> False <$ logLine (T.unpack (name entry) ++ ": " ++ describe err)) (const (pure True)) outcome
  unless (and results) $ fail "Some declarations are not settled yet"
  where
    decideOn stage entry mine noted attempts = do
      fresh <- freshBeside (current entry)
      raw <- readOptionalFile (current entry)
      let (found, revision') = observe mine raw
          -- Stored without its content, before this declaration shared it.
          stored = case found of
            T.Own | share entry && isNothing (raw >>= storedNote >>= content) -> T.Damaged
            _ -> found
          label = T.unpack (name entry)
      -- A value from before the namespace came up decides nothing; the mark
      -- that it is fresh runs this again.
      if not fresh
        then logLine (label ++ ": the mesh has not read the stored value from etcd yet")
        else case Kernel.decide (since noted) stored of
          T.Current -> logLine (label ++ ": the service follows this instance's declaration")
          T.Superseded -> logLine (label ++ ": the service follows a declaration that another instance saw later; this instance's applies nothing")
          T.Propose
            | attempts <= 0 -> fail "etcd has not stored this instance's declaration yet"
            | otherwise -> do
                handOff stage 0o644 (proposal entry) (BL.toStrict (encode (Proposal revision' (toJSON noted))))
                -- When instances propose at once, one declaration is stored,
                -- which the next look decides on.
                changed <- changeOf (current entry) raw 20
                unless changed $ fail "etcd has not stored this instance's declaration yet"
                decideOn stage entry mine noted (attempts - 1)

-- The record of when this instance first saw its declaration: kept while the
-- declaration stays the same, and taken anew for any other, also for an
-- older one that a rollback brings back. It is always later than the record
-- that it replaces and than the shared value of that same declaration, which a
-- clock that was ahead, here or on another machine, can have dated in the future.
ownNote :: Entry -> Declaration -> IO Noted
ownNote entry mine = do
  held <- readHeld recordVersion parseJSON (recordFile entry)
  case held of
    Held n | declared n == mine -> pure n
    -- A record that cannot be read could hide a later time: guessed anew,
    -- it would let this instance take a newer declaration back.
    Unusable reason -> fail (recordFile entry ++ ": " ++ reason)
    _ -> do
      now <- floor <$> getPOSIXTime
      shared <- (>>= storedNote) <$> readOptionalFile (current entry)
      let earliest = case held of
            Held n -> 1 + maximum (since n : [since s | Just s <- [shared], declared s == declared n])
            _ -> 0
          fresh = Noted mine (max earliest now) Nothing
          directory = takeDirectory (recordFile entry)
      createDirectoryIfMissing True directory
      setFileMode directory 0o700
      privateFile (recordFile entry) >>= \f -> write Durable (Just 0o600) f (encodeState recordVersion fresh)
      pure fresh

-- Whether the file differs from what it was within so many seconds.
changeOf :: FilePath -> Maybe ByteString -> Double -> IO Bool
changeOf path before seconds = do
  deadline <- (+ seconds) <$> getMonotonicTime
  let loop = do
        now <- readOptionalFile path
        if now /= before
          then pure True
          else do
            time <- getMonotonicTime
            if time >= deadline then pure False else threadDelay 200000 >> loop
  loop

-- Whether the shared values beside this one are fresh: read from etcd since
-- the workload's namespace came up, as the mesh marks them. A workload that
-- restarts keeps its namespace, whose values the agent keeps current; one
-- that starts anew has them from before until the agent has read etcd.
freshBeside :: FilePath -> IO Bool
freshBeside value = do
  raw <- readOptionalFile (takeDirectory (takeDirectory value) </> ".fresh.json")
  pure $ case raw >>= decodeStrict' of
    Just (Object o) -> isJust (parseMaybe thisVersion o)
    _ -> False

-- 0 when the stored declaration is this instance's, 1 when it is not, and 2
-- when that cannot be told: also while the stored value is not known to be
-- fresh, and while the machine has not given the workload this instance's
-- declaration for the file. One line on standard output says which, or with
-- `json` one object that also gives the generation of the stored
-- declaration, the time when an instance first saw it, while the value is
-- fresh. The mark is read before and after the value, which netd writes
-- before marking it and after removing the mark.
check :: Bool -> FilePath -> FilePath -> FilePath -> IO ExitCode
check json declarationFile valueFile ownFile = do
  found <- trySync $ do
    fileDigest <- digestOf declarationFile
    given <- readHeld ownVersion (withObject "declaration" parseDeclaration) ownFile
    before <- freshBeside valueFile
    raw <- readOptionalFile valueFile
    after <- freshBeside valueFile
    let mine = case given of
          Held d | digest d == fileDigest -> Just d
          _ -> Nothing
    pure (mine, before && after, raw)
  let (code, answer', message, generation) = case found of
        Left err -> (ExitFailure 2, "unknown", "unknown: " ++ describe err, Nothing)
        Right (mine, fresh, raw) ->
          let stored = maybe T.Absent (\d -> fst (observe d raw)) mine
              -- When the stored value is fresh and a declaration, its time.
              storedSince = case stored of
                T.Own -> since <$> (raw >>= storedNote)
                T.Other at -> Just at
                _ -> Nothing
           in case Kernel.answer (fresh && isJust mine) stored of
                T.Follows -> (ExitSuccess, "current", "current: the service follows this instance's declaration", storedSince)
                T.Unknown
                  | isJust mine -> (ExitFailure 2, "unknown", "unknown: the mesh has not read the stored declaration from etcd since the workload's namespace came up", Nothing)
                  | otherwise -> (ExitFailure 2, "unknown", "unknown: the machine has not recorded this instance's declaration of the file yet", Nothing)
                T.Another ->
                  ( ExitFailure 1,
                    "another",
                    "not current: " ++ case stored of
                      T.Other at -> "the service follows a declaration that another instance first saw at " ++ show at
                      T.Damaged -> "the stored value is no declaration"
                      _ -> "no declaration is stored yet",
                    storedSince
                  )
  if json
    then
      BL.putStr . (<> "\n") . encode $
        object
          [ "version" .= (1 :: Int),
            "answer" .= (answer' :: Text),
            "own" .= if answer' == "unknown" then Nothing else Just (code == ExitSuccess),
            "generation" .= generation,
            "message" .= message
          ]
    else putStrLn message
  pure code

storedNote :: ByteString -> Maybe Noted
storedNote bytes = case eitherDecodeStrict' bytes of
  Right (Stored _ value') | Success n <- fromJSON value' -> Just n
  _ -> Nothing
