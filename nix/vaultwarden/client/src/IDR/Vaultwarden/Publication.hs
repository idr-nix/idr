{-# LANGUAGE DeriveAnyClass #-}

-- Logins in a collection. The item of a publication carries the publication's
-- name in a custom field, so the machine has to remember nothing about it.
module IDR.Vaultwarden.Publication (Publication, title, Memory, remember, pass) where

import Control.Exception (throwIO)
import Control.Monad (forM, unless, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Function (on)
import Data.IORef
import Data.List (nubBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Common.Log (trySync)
import IDR.Vaultwarden.Api (Api, Failure (..), credential, credentialFile, fetch, refusable)
import IDR.Vaultwarden.Cli (Session, change, entries, query, sync)
import IDR.Vaultwarden.Loop (Outcome (..), isolate)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (ExitSuccess))
import System.Process
import System.Timeout (timeout)

data Publication = Publication
  { name :: Text,
    organization :: Text,
    collection :: Maybe Text,
    external :: Maybe Text,
    item :: Maybe Text,
    label :: Text,
    username :: Maybe Text,
    password :: FilePath,
    totp :: Maybe FilePath,
    uris :: Maybe [Uri],
    verify :: Maybe [String]
  }
  deriving (Generic, FromJSON)

data Uri = Uri {uri :: Maybe Text, match :: Maybe Int}
  deriving (Eq, Generic, FromJSON, ToJSON)

stop :: String -> IO a
stop = throwIO . Stopped

title :: Publication -> String
title p = T.unpack p.name

-- Published is an item as the server had it when it last held the declared
-- login. Withheld is a login that differs from the item and that the target
-- did not accept, so the command decides before another session is opened.
data Memory = Published {ident :: Text, home :: Text, revision :: Text} | Withheld

remember :: IO (IORef (Map Text Memory))
remember = newIORef Map.empty

data Item = Item {id :: Text, title' :: Text, revised :: Text, marks :: [Text], body :: Object}

field :: Text
field = "idr-publication"

parseItem :: Value -> Parser Item
parseItem = withObject "item" $ \o -> do
  fields <- fromMaybe [] <$> o .:? "fields"
  marks <- mapM (withObject "field" (\f -> (,) <$> f .:? "name" <*> f .:? "value")) fields
  Item
    <$> o .: "id"
    <*> o .: "name"
    <*> o .: "revisionDate"
    <*> pure [value | (Just key, Just value) <- marks, key == field]
    <*> pure o

-- The server's own reading of an item, without its contents.
stored :: Api -> Text -> IO (Text, [Text])
stored api ident =
  fetch api "Reading the item" ("/api/ciphers/" <> T.encodeUtf8 ident) [] $
    withObject "item" (\o -> (,) <$> o .: "revisionDate" <*> o .: "collectionIds")

unchanged :: Api -> Memory -> IO Bool
unchanged _ Withheld = pure False
unchanged api known = either (const False) (\(revision, homes) -> revision == known.revision && known.home `elem` homes) <$> refusable (stored api known.ident)

-- Whether the target accepts the login now. The output may quote it.
accepted :: Publication -> [String] -> IO Bool
accepted p command = do
  file <- credentialFile p.password
  inherited <- getEnvironment
  let process = proc (concat (take 1 command)) (drop 1 command)
      login = [("LOGIN_USERNAME", maybe "" T.unpack p.username), ("LOGIN_PASSWORD_FILE", file)]
      closed = process {env = Just (nubBy ((==) `on` fst) (login ++ inherited)), close_fds = True}
  result <- timeout 60000000 (trySync (readCreateProcessWithExitCode closed ""))
  pure (case result of Just (Right (ExitSuccess, _, _)) -> True; _ -> False)

data Login = Login {declared :: Publication, secret :: Text, code :: Maybe Text}

-- The item with the declared values, and everything else as it is.
apply :: Login -> Object -> Object
apply login old = KM.insert "name" (toJSON p.label) . KM.insert "login" (Object changed) . KM.insert "fields" (toJSON marked) $ old
  where
    p = login.declared
    inner = case KM.lookup "login" old of
      Just (Object o) -> o
      _ -> KM.empty
    changed =
      KM.fromList (("password", toJSON login.secret) : [("username", toJSON u) | Just u <- [p.username]] ++ [("totp", toJSON c) | Just c <- [login.code]] ++ [("uris", toJSON u) | Just u <- [p.uris], Just u /= known])
        `KM.union` inner
    known = KM.lookup "uris" inner >>= parseMaybe parseJSON
    fields = fromMaybe [] (KM.lookup "fields" old >>= parseMaybe parseJSON) :: [Value]
    marked = if any ((== Just (Just field)) . parseMaybe (withObject "field" (.:? "name"))) fields then fields else fields ++ [marker p]

marker :: Publication -> Value
marker p = object ["name" .= field, "value" .= p.name, "type" .= (0 :: Int)]

current :: Login -> Item -> Bool
current login i = apply login i.body == KM.insert "fields" (fromMaybe (Array mempty) (KM.lookup "fields" i.body)) i.body

place :: Session -> Publication -> IO Text
place session p = do
  granted <- query session "Reading the collections" "/list/object/collections" [] (entries (withObject "collection" (\o -> (,,) <$> o .: "id" <*> o .: "organizationId" <*> o .:? "externalId")))
  case [ident | (ident, owner, external) <- granted, owner == p.organization, maybe (isJust p.external && external == p.external) (== ident) p.collection] of
    [ident] -> pure ident
    [] -> stop "The account has no access to the collection yet"
    _ -> stop "Several collections have the declared external ID"

-- The one item of the publication, if there is any. Whatever leaves a doubt
-- stops here, before it could overwrite or duplicate somebody's item.
locate :: Session -> Text -> Publication -> IO (Maybe Item)
locate session home p = do
  live <- items [("collectionid", Just (T.encodeUtf8 home))]
  trash <- items [("trash", Just "true")]
  let marked = [i | i <- live, p.name `elem` i.marks]
      named = [i | i <- live, i.title' == p.label, null i.marks]
      chosen = case p.item of
        Nothing -> marked
        Just ident -> [i | i <- live, i.id == ident] ++ [i | i <- marked, i.id /= ident]
  case chosen of
    [i]
      | i.marks `notElem` [[], [p.name]] -> stop "The item belongs to another publication"
      | KM.lookup "type" i.body /= Just (Number 1) -> stop "The item is not a login"
      | otherwise -> pure (Just i)
    [] -> do
      when (any (\i -> p.name `elem` i.marks || Just i.id == p.item) trash) $
        stop "The item is in the trash. Restore it or delete it for good"
      when (isJust p.item) (stop "The collection has no item with the declared ID")
      unless (null named) $
        stop "The collection has another item of this name. Declare its ID to manage it, or rename it"
      pure Nothing
    _ -> stop "Several items carry this publication. Delete all but one"
  where
    items parameters = query session "Reading the items" "/list/object/items" parameters (entries parseItem)

refusal :: String
refusal = "The target does not accept the login yet, so it is not published"

publish :: Api -> Session -> IO () -> Bool -> Login -> IO Memory
publish api session guardWrite proven login = do
  home <- place session p
  locate session home p >>= attempt home (4 :: Int) proven
  where
    p = login.declared
    attempt _ 0 _ _ = stop "The item keeps changing while it is published"
    attempt home left proven' found
      | Just i <- found,
        current login i = do
          (revision, _) <- stored api i.id
          if moment revision == moment i.revised
            then pure (Published i.id home revision)
            else synced home >>= attempt home (left - 1) proven'
      | otherwise = do
          ok <- if proven' then pure True else maybe (pure True) (accepted p) p.verify
          if not ok
            then pure Withheld
            else do
              guardWrite
              result <- refusable $ case found of
                Just i -> change session "Updating the item" "PUT" ("/object/item/" <> T.encodeUtf8 i.id) [] (Just (Object (apply login i.body)))
                Nothing -> change session "Creating the item" "POST" "/object/item" [] (Just (new home))
              case result of
                -- The CLI has taken over the server's answer.
                Right () -> locate session home p >>= attempt home (left - 1) True
                -- The server refuses an edit of an outdated reading.
                Left message -> do
                  now <- synced home
                  when (fmap (.body) now == fmap (.body) found) (throwIO (Refused message))
                  attempt home (left - 1) True now
    synced home = sync session >> locate session home p
    -- The CLI keeps milliseconds.
    moment = T.take 23
    new home =
      Object . apply login $
        KM.fromList ["type" .= (1 :: Int), "organizationId" .= p.organization, "collectionIds" .= [home], "notes" .= Null, "favorite" .= False, "reprompt" .= (0 :: Int)]

pass :: Api -> IO Session -> IORef (Map Text Memory) -> IO () -> [Publication] -> IO [Outcome]
pass api cli memory guardWrite publications = forM publications $ \p -> isolate (title p) $ do
  known <- Map.lookup p.name <$> readIORef memory
  settled <- maybe (pure False) (unchanged api) known
  if settled
    then pure (done p Nothing)
    else do
      modifyIORef' memory (Map.delete p.name)
      proven <- case (known, p.verify) of
        (Just Withheld, Just command) -> Just <$> accepted p command
        _ -> pure Nothing
      result <-
        if proven == Just False
          then pure Withheld
          else do
            login <- Login p <$> credential p.password <*> traverse credential p.totp
            session <- cli
            publish api session guardWrite (proven == Just True) login
      modifyIORef' memory (Map.insert p.name result)
      pure . done p $ case result of
        Withheld -> Just refusal
        Published {} -> Nothing
  where
    done p problem = Outcome {name = title p, problem, notes = [], gauges = []}
