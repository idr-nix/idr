{-# LANGUAGE DeriveAnyClass #-}

-- Members, their grants and the collections of an existing organization.
-- Vaultwarden replaces a whole list of grants at once, so grants are written
-- for one member at a time and never for a collection, where a failure could
-- take away other people's access.
module IDR.Vaultwarden.Organization (Organization, title, pass) where

import Control.Exception (throwIO)
import Control.Monad (filterM, forM_, unless, void, when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser)
import Data.ByteString (ByteString)
import Data.Function (on)
import Data.IORef
import Data.List (find, intercalate, nub, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import GHC.Generics (Generic)
import IDR.Vaultwarden.Api (Api, Failure (..), Scope (..), authorize, fetch, refusable, send)
import IDR.Vaultwarden.Cli (Session, change, entries, query)
import IDR.Vaultwarden.Loop (Outcome (..))
import IDR.Vaultwarden.Types
import MAlonzo.Code.IDR.Vaultwarden.Foreign qualified as Kernel

data Organization = Organization
  { name :: Text,
    id :: Text,
    credential :: FilePath,
    verifiesAddresses :: Bool,
    confirm :: Bool,
    collections :: Map Text Collection,
    members :: [Person]
  }
  deriving (Generic, FromJSON)

title :: Organization -> String
title org = T.unpack org.name

data Collection = Collection {id :: Maybe Text, name :: Text}
  deriving (Generic, FromJSON)

data Person = Person {name :: Text, email :: Text, grants :: Map Text Permission}

-- Vaultwarden keeps addresses in lower case, also beyond ASCII.
instance FromJSON Person where
  parseJSON = withObject "person" $ \o ->
    Person <$> o .: "name" <*> (T.toLower <$> o .: "email") <*> o .: "grants"

data Permission = Read | Edit | Manage

instance FromJSON Permission where
  parseJSON = withText "permission" $ \case
    "read" -> pure Read
    "edit" -> pure Edit
    "manage" -> pure Manage
    _ -> fail "Unknown permission"

data Grant = Grant {readOnly :: Bool, hidePasswords :: Bool, manage :: Bool}
  deriving (Eq)

grantOf :: Permission -> Grant
grantOf = \case
  Read -> Grant True False False
  Edit -> Grant False False False
  Manage -> Grant False False True

data Member = Member
  { id :: Text,
    user :: Text,
    email :: Text,
    state :: State,
    kind :: Int,
    external :: Text,
    permissions :: Maybe Object,
    groups :: Value,
    grants :: Map Text Grant
  }

member :: Value -> Parser Member
member = withObject "member" $ \o -> do
  status <-
    o .: "status" >>= \case
      -1 -> pure Revoked
      0 -> pure Invited
      1 -> pure Accepted
      2 -> pure Confirmed
      other -> fail ("Unknown membership status " ++ show (other :: Int))
  granted <- o .: "collections" >>= mapM (withObject "grant" (\g -> (,) <$> g .: "id" <*> (Grant <$> g .: "readOnly" <*> g .: "hidePasswords" <*> g .: "manage")))
  Member
    <$> o .: "id"
    <*> o .: "userId"
    <*> (T.toLower <$> o .: "email")
    <*> pure status
    <*> o .: "type"
    <*> (fromMaybe "" <$> o .:? "externalId")
    <*> o .:? "permissions"
    <*> o .: "groups"
    <*> pure (Map.fromList granted)

role :: Member -> Role
role m = case m.kind of
  0 -> Owner
  2 -> User
  _ -> Elevated

-- Owners, Admins and people with the custom right to every collection.
fullAccess :: Member -> Bool
fullAccess m = m.kind < 2 || (m.permissions >>= KM.lookup "editAnyCollection") == Just (Bool True)

active, retired :: Text
active = "idr:"
retired = "idr:revoked:"

-- A marker that names another address belongs to somebody who has taken over
-- the declared one. Without a declaration it is still the controller's.
markOf :: Bool -> Member -> Mark
markOf declared m
  | T.null m.external = Unmarked
  | Just address <- T.stripPrefix retired m.external = own Retired address
  | Just address <- T.stripPrefix active m.external = own Ours address
  | otherwise = Foreign
  where
    own mark address = if declared && address /= m.email then Foreign else mark

path :: Organization -> ByteString -> ByteString
path org rest = "/api/organizations/" <> T.encodeUtf8 org.id <> rest

complete :: (Value -> Parser a) -> Value -> Parser [a]
complete parser value = flip (withObject "list") value $ \o -> do
  more <- o .:? "continuationToken"
  unless (isNothing (more :: Maybe Text)) (fail "A partial list")
  entries parser value

-- The members and the controller's own address, and what shows that the list
-- is not to be trusted. Changes follow from who is absent.
data Reading = Reading {flaw :: Maybe String, own :: Maybe Text, members :: [Member]}

readMembers :: Api -> Text -> Organization -> IO Reading
readMembers api account org = do
  found <- fetch api "Reading the members" (path org "/users") [("includeCollections", Just "true"), ("includeGroups", Just "true")] (complete member)
  let distinct f = Set.size (Set.fromList (map f found)) == length found
      confirmed f = any (\m -> f m && m.state == Confirmed) found
      flaw
        | not (distinct (.id) && distinct (.email) && confirmed ((== Owner) . role)) = Just "The list of members is incomplete"
        | not (confirmed (\m -> m.user == account && m.kind < 2)) = Just "The controller's account is not a confirmed Admin"
        | otherwise = Nothing
  pure (Reading flaw (listToMaybe [m.email | m <- found, m.user == account]) (filter (\m -> m.user /= account) found))

-- A declared collection has an ID, does not exist yet, or needs a person.
data Place = Known Text | Missing Collection | Unclear String

readCollections :: Api -> Organization -> IO (Map Text Place)
readCollections api org = do
  found <- fetch api "Reading the collections" (path org "/collections/details") [] (complete (withObject "collection" (\o -> (,) <$> o .: "id" <*> o .:? "externalId")))
  pure . flip Map.mapWithKey org.collections $ \key declared ->
    case (declared.id, [ident | (ident, Just external) <- found, external == active <> key]) of
      (Just known, _)
        | any ((== known) . fst) found -> Known known
        | otherwise -> Unclear ("No collection has the ID declared for " ++ T.unpack key)
      (Nothing, []) -> Missing declared
      (Nothing, [ident]) -> Known ident
      _ -> Unclear ("Several collections have the external ID " ++ T.unpack (active <> key))

create :: IO Session -> IO () -> (IO () -> IO ()) -> Organization -> Map Text Collection -> IO ()
create cli guardWrite attempt org missing = do
  session <- cli
  taken <- query session "Reading the collection names" "/list/object/org-collections" scope (entries (withObject "collection" (.: "name")))
  forM_ (Map.toList missing) $ \(key, declared) -> attempt $ do
    when (declared.name `elem` (taken :: [Text])) . throwIO . Refused $
      "A collection named " ++ T.unpack declared.name ++ " exists. Declare its ID to manage it"
    guardWrite
    change session ("Creating the collection " ++ T.unpack key) "POST" "/object/org-collection" scope . Just $
      object ["organizationId" .= org.id, "name" .= declared.name, "externalId" .= (active <> key), "groups" .= ([] :: [Value]), "users" .= ([] :: [Value])]
  where
    scope = [("organizationId", Just (T.encodeUtf8 org.id))]

data Subject = Subject {person :: Maybe Person, found :: Maybe Member, action :: Action}

decide :: Organization -> Reading -> [Subject]
decide org reading =
  [subject (Just p) (Map.lookup p.email byAddress) | p <- org.members, Just p.email /= reading.own]
    ++ [subject Nothing (Just m) | m <- reading.members, m.email `Set.notMember` declared]
  where
    byAddress = Map.fromList [(m.email, m) | m <- reading.members]
    declared = Set.fromList (map (.email) org.members)
    subject p m =
      let known = not (null p)
          (s, k, r) = maybe (Absent, Unmarked, User) (\x -> (x.state, markOf known x, role x)) m
       in Subject p m (Kernel.decide (null reading.flaw) known org.verifiesAddresses org.confirm s k r)

called :: Subject -> String
called s = T.unpack (maybe (maybe "" (.email) s.found) (.name) s.person)

directory :: Organization -> Scope
directory org = Directory org.id org.credential

data Entry = Entry {address :: Text, mark :: Text, deleted :: Bool}

-- Members that are not listed stay as they are. The server restores a listed
-- member unless it is deleted, so nobody is listed whom a person had revoked
-- when the members were read. A revocation in the moments since then would be
-- undone. Only adopting, inviting and restoring list anybody.
importMembers :: Api -> IO () -> Organization -> String -> [Entry] -> IO ()
importMembers api guardWrite org label listed = unless (null listed) $ do
  guardWrite
  send api (directory org) label "POST" "/api/public/organization/import" . Just $
    object
      [ "groups" .= ([] :: [Value]),
        "members" .= [object ["email" .= e.address, "externalId" .= e.mark, "deleted" .= e.deleted] | e <- listed],
        "overwriteExisting" .= False
      ]

marked :: Text -> Entry
marked address = Entry address (active <> address) False

-- The marker keeps the address it was made for, which tells its member from
-- somebody who is declared with the member's present address later.
withdrawn :: Member -> Entry
withdrawn m = Entry m.email (retired <> fromMaybe m.email (T.stripPrefix active m.external)) True

-- Declared collections as declared, and the rest as it is.
desired :: Map Text Text -> Person -> Member -> Map Text Grant
desired idents p m = Map.union granted (Map.withoutKeys m.grants (Set.fromList (Map.elems idents)))
  where
    granted = Map.fromList [(ident, grantOf permission) | (key, permission) <- Map.toList p.grants, Just ident <- [Map.lookup key idents]]

-- Vaultwarden always reports a custom member's edit grant as manageable.
same :: Member -> Map Text Grant -> Map Text Grant -> Bool
same m = (==) `on` Map.map (if m.kind == 2 then Prelude.id else \g -> g {manage = g.manage || not (g.readOnly || g.hidePasswords)})

grant :: Api -> IO () -> Organization -> Map Text Text -> Subject -> IO ()
grant api guardWrite org idents s = case (s.person, s.found) of
  (Just p, Just m) | not (fullAccess m), wanted <- desired idents p m, not (same m wanted m.grants) -> replace api guardWrite org s m wanted
  _ -> pure ()

replace :: Api -> IO () -> Organization -> Subject -> Member -> Map Text Grant -> IO ()
replace api guardWrite org s m wanted = do
  guardWrite
  send api Account ("Granting access to " ++ called s) "PUT" (path org ("/users/" <> T.encodeUtf8 m.id)) . Just $
    object
      [ "type" .= m.kind,
        "permissions" .= fromMaybe KM.empty m.permissions,
        "groups" .= m.groups,
        "collections" .= [object ["id" .= ident, "readOnly" .= g.readOnly, "hidePasswords" .= g.hidePasswords, "manage" .= g.manage] | (ident, g) <- Map.toList wanted]
      ]

pass :: Api -> Text -> IO Session -> IO () -> Organization -> IO Outcome
pass api account cli guardWrite org = do
  refusals <- newIORef []
  -- What the server refuses for one person does not hold up the others.
  let tried write = refusable write >>= either (\message -> False <$ modifyIORef' refusals (message :)) (const (pure True))
      attempt = void . tried
      -- Only the organization's key can restore, adopt and invite. While it is
      -- refused, each attempt would count towards the server's sign-in limit.
      settle idents enrolling reading = do
        let subjects = decide org reading
            chosen a = [(s, m) | s <- having a subjects, Just m <- [s.found]]
        forM_ reading.flaw (throwIO . Unavailable)
        granted <- filterM (tried . grant api guardWrite org idents) (filter ((`elem` [Maintain, Await, Confirm]) . (.action)) subjects)
        if not enrolling
          then pure (subjects, having Confirm granted)
          else do
            -- Restoring revives the old grants, so the declared ones come first.
            returning <-
              if Map.size idents < Map.size org.collections
                then pure []
                else filterM (\(s, m) -> tried (grant api guardWrite org idents s >> importMembers api guardWrite org ("Restoring " ++ called s) [marked m.email])) (chosen Restore)
            -- The server hides that a User has kept an Admin's access to
            -- everything after a change of role. Writing the grants ends it.
            adopted <- filterM (\(s, m) -> tried (when (role m == User) (replace api guardWrite org s m m.grants))) (chosen Adopt)
            attempt $ importMembers api guardWrite org "Marking members" [marked m.email | (_, m) <- adopted]
            let invited = [p.email | s <- having Invite subjects, Just p <- [s.person]]
            forM_ invited $ \address -> attempt (importMembers api guardWrite org ("Inviting " ++ T.unpack address) [marked address])
            if null returning && null adopted && null invited
              then pure (subjects, having Confirm granted)
              else do
                after <- readMembers api account org
                -- Where a policy forbids the member, the import succeeds and
                -- saves only the marker. Without the retired one the next pass
                -- would take the state for a person's revocation.
                let kept = [(s, m) | (s, m) <- returning, any (\x -> x.id == m.id && x.state == Revoked) after.members]
                    retry x = maybe x (\(_, m) -> x {external = m.external}) (find (\(_, m) -> m.id == x.id) kept)
                forM_ kept $ \(s, _) ->
                  modifyIORef' refusals (("Vaultwarden keeps " ++ called s ++ " revoked. A policy requires two-step login or forbids membership in several organizations") :)
                attempt $ importMembers api guardWrite org "Marking revoked members" [Entry m.email m.external True | (_, m) <- kept]
                settle idents False (Reading after.flaw after.own (map retry after.members))
  unless (Set.size (Set.fromList (map (.email) org.members)) == length org.members) $
    throwIO (Stopped "Several members are declared with one address")
  before <- readMembers api account org
  forM_ before.flaw (throwIO . Unavailable)
  keyed <- tried (authorize api (directory org))
  when keyed . attempt $ importMembers api guardWrite org "Revoking memberships" [withdrawn m | s <- having Revoke (decide org before), Just m <- [s.found]]
  existing <- readCollections api org
  let missing = Map.mapMaybe (\case Missing declared -> Just declared; _ -> Nothing) existing
  (places, reading) <-
    if null missing
      then pure (existing, before)
      else do
        attempt (create cli guardWrite attempt org missing)
        (,) <$> readCollections api org <*> readMembers api account org
  let idents = Map.mapMaybe (\case Known ident -> Just ident; _ -> Nothing) places
  modifyIORef' refusals ([message | Unclear message <- Map.elems places] ++)
  (subjects, admitted) <- settle idents keyed reading
  unless (null admitted) . attempt $ do
    session <- cli
    forM_ [(s, m) | s <- admitted, Just m <- [s.found]] $ \(s, m) -> attempt $ do
      guardWrite
      change session ("Confirming " ++ called s) "POST" ("/confirm/org-member/" <> T.encodeUtf8 m.id) [("organizationId", Just (T.encodeUtf8 org.id))] Nothing
  refused <- reverse <$> readIORef refusals
  pure
    Outcome
      { name = title org,
        problem = if null refused then Nothing else Just (intercalate "; " (nub refused)),
        notes = [label ++ ": " ++ intercalate ", " (sort people) | (a, _, label) <- reported, people@(_ : _) <- [map called (having a subjects)]],
        gauges = [(state, length (having a subjects)) | (a, state, _) <- reported] ++ [("unmanaged", length (unmanaged subjects))]
      }
  where
    having a = filter ((== a) . (.action))
    unmanaged subjects = [m | Subject Nothing (Just m) Leave <- subjects, m.state /= Revoked, role m /= Owner]
    reported =
      [ (Await, "waiting", "An Owner has to confirm"),
        (ByHand, "revoked_by_hand", "Declared, but revoked by a person or a policy"),
        (Conflict, "conflict", "The address belongs to another directory's member or to somebody renamed"),
        (Protected, "owner_left", "No longer declared, but an Owner, whom only an Owner can remove")
      ]
