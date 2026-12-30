module Main (main) where

import BranchProtection qualified
import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.Aeson
import Data.Aeson.KeyMap qualified as K
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as L
import Data.IORef
import Data.List (find, intercalate, isPrefixOf, stripPrefix, union)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Text.IO qualified as T
import Data.Time.Clock.POSIX
import GHC.Generics (Generic)
import MAlonzo.Code.Access (withdraw)
import Network.HTTP.Client
import Network.HTTP.Types (statusCode, urlEncode)
import System.Directory
import System.Environment
import System.Exit
import System.IO
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Process
import Text.Read (readMaybe)

type Named = Map String

data Source = Source {kind :: String, flags :: [String], files :: Named String} deriving (Generic, FromJSON)

data Actions = Actions {secrets :: Named FilePath, variables :: Named Text} deriving (Generic, FromJSON)

data Resource = Resource {create :: Object, settings :: Object, actions :: Maybe Actions, branchProtections :: Maybe (Named (Maybe Object))} deriving (Generic, FromJSON)

data User = User {profile :: Resource, password :: Maybe FilePath, existingId :: Maybe Int, subject :: Maybe Text, repositories :: Named Resource} deriving (Generic, FromJSON)

data Team = Team {profile :: Resource, members :: [String], repositories :: [String]} deriving (Generic, FromJSON)

data Org = Org {profile :: Resource, teams :: Named Team, repositories :: Named Resource} deriving (Generic, FromJSON)

data Plan = Plan {sources :: Named Source, provider :: Maybe String, population :: Named Text, users :: Named User, organizations :: Named Org, base :: String} deriving (Generic, FromJSON)

data Identity = Identity {uid :: Int, source :: Int, subject :: Text} deriving (Generic, Eq, FromJSON, ToJSON)

data Grants = Grants {teamId :: Int, members :: [Int], repositories :: [Int], awaiting :: Maybe [String]} deriving (Generic, Eq, FromJSON, ToJSON)

data ActionNames = ActionNames {parent :: Integer, secrets :: S.Set String, variables :: S.Set String} deriving (Generic, Eq, FromJSON, ToJSON)

data Record = Record
  { version :: Int,
    appliedAt :: Integer,
    accounts :: Named Identity,
    pending :: Named (Int, Text),
    grants :: Named Grants,
    offboarded :: Maybe (S.Set Int),
    actionNames :: Maybe (Named ActionNames)
  }
  deriving (Generic, Eq, FromJSON, ToJSON)

data Runtime = Runtime {forge :: FilePath, primary :: FilePath, gate :: [String]}

data Api = Api {manager :: Manager, plan :: Plan, token :: B.ByteString, runtime :: Runtime, ownership :: IORef Record}

atomic :: FilePath -> L.ByteString -> IO ()
atomic path bytes = L.writeFile (path ++ ".new") bytes >> renameFile (path ++ ".new") path

load :: (FromJSON a) => FilePath -> IO a
load path = eitherDecodeFileStrict path >>= either (const $ fail ("invalid " ++ path)) pure

credential :: String -> IO FilePath
credential key = do
  directory <- getEnv "CREDENTIALS_DIRECTORY"
  pure (directory ++ "/" ++ key)

current :: Runtime -> IO Bool
current rt = case rt.gate of
  [] -> fail "missing declaration check"
  ["--local"] -> pure True
  cmd : args -> do
    (status, _, _) <- readProcessWithExitCode cmd args ""
    pure (status == ExitSuccess)

guardWrite :: Runtime -> IO ()
guardWrite rt = current rt >>= flip unless (fail "declaration is not current")

saveOwnership :: Api -> Record -> IO ()
saveOwnership api record = do
  atomic "ownership.json" (encode record)
  writeIORef api.ownership record

-- A later resource can fail and the next deployment can omit this one.
-- Keep both sets of IDs until withdrawal succeeds, without advancing the
-- time of the last complete application.
remember :: Api -> (Record -> Record) -> IO ()
remember api change = do
  before <- readIORef api.ownership
  let after = change before
  when (after /= before) $ do
    guardWrite api.runtime
    saveOwnership api after

cli :: Runtime -> Named String -> [String] -> IO String
cli rt files args = do
  envVars <- getEnvironment
  (code, out, _) <- readCreateProcessWithExitCode (proc rt.forge (["--config", rt.primary, "admin"] ++ args)) {env = Just (M.toList files ++ envVars)} ""
  unless (code == ExitSuccess) $ fail "Forgejo administration command failed"
  pure out

-- A single create issues the token. Never mint a token for a pre-existing
-- account on the strength of its name.
bootstrap :: Runtime -> IO B.ByteString
bootstrap rt = do
  exists <- doesFileExist "admin.token"
  unless exists $ do
    guardWrite rt
    out <- cli rt M.empty ["user", "create", "--username=idr-admin", "--email=idr-admin@localhost.invalid", "--admin", "--random-password", "--random-password-length=64", "--must-change-password=false", "--access-token", "--access-token-name=idr", "--access-token-scopes=all"]
    case mapMaybe (stripPrefix "Access token was successfully created... ") (lines out) of
      [token] | not (null token) -> atomic "admin.token" (L.fromStrict $ B.pack token)
      _ -> fail "missing administrative token"
  B.readFile "admin.token"

configure :: Runtime -> Plan -> IO (Maybe Int)
configure rt plan = do
  guardWrite rt
  let list = do
        out <- cli rt M.empty ["auth", "list", "--vertical-bars", "--pad-char= "]
        pure $ M.fromList [(name, i) | row <- lines out, n : label : _ <- [T.splitOn "|" (T.pack row)], let name = T.unpack (T.strip label), Just i <- [readMaybe (T.unpack n) :: Maybe Int]]
  before <- list
  forM_ (M.toList plan.sources) $ \(name, s) -> do
    guardWrite rt
    let action = case M.lookup name before of
          Nothing -> ["add-" ++ s.kind]
          Just i -> ["update-" ++ s.kind, "--id=" ++ show i]
    files <- traverse credential s.files
    void $ cli rt files (["auth"] ++ action ++ ["--name=" ++ name] ++ s.flags)
  after <- list
  forM plan.provider $ \name -> maybe (fail "missing OIDC provider") pure (M.lookup name after)

segment :: String -> String
segment = B.unpack . urlEncode False . encodeUtf8 . T.pack

request :: Api -> B.ByteString -> String -> Object -> IO (Maybe Value)
request api verb path body = send api verb path body (pure ()) >>= checked verb path

send :: Api -> B.ByteString -> String -> Object -> IO () -> IO (Int, Value)
send api verb path body beforeSend = do
  req <- parseRequest (api.plan.base ++ path)
  when (verb /= "GET") $ guardWrite api.runtime
  beforeSend
  let headers = [("Authorization", "token " <> api.token), ("Content-Type", "application/json"), ("X-Forgejo-Read-Primary", "true")]
  result <- httpLbs req {method = verb, redirectCount = 0, requestHeaders = headers, requestBody = RequestBodyLBS (if K.null body then "" else encode body)} api.manager
  pure (statusCode (responseStatus result), fromMaybe Null (decode $ responseBody result))

checked :: B.ByteString -> String -> (Int, Value) -> IO (Maybe Value)
checked verb path (code, value)
  | code == 404 && verb == "GET" = pure Nothing
  | code >= 200 && code < 300 = pure (Just value)
  | otherwise = fail (B.unpack verb ++ " " ++ path ++ " returned " ++ show code)

as :: (FromJSON a) => Value -> IO a
as v = case fromJSON v of
  Success x -> pure x
  Error _ -> fail "unexpected Forgejo response"

field :: (FromJSON a) => Key -> Object -> IO a
field k o = maybe (fail "missing API field") as (K.lookup k o)

get :: Api -> String -> IO (Maybe Object)
get api path = request api "GET" path K.empty >>= traverse as

pages :: Api -> String -> IO [Object]
pages api path = loop (1 :: Int)
  where
    loop n = do
      rows <- request api "GET" (path ++ "?limit=50&page=" ++ show n) K.empty >>= maybe (fail "missing collection") as
      if null rows then pure [] else (rows ++) <$> loop (n + 1)

write :: Api -> B.ByteString -> String -> Object -> IO ()
write api verb path body = void (request api verb path body)

ensure :: Api -> String -> String -> Object -> Resource -> IO Object
ensure api path collection name resource = do
  found <- get api path
  case found of
    Nothing -> write api "POST" collection (name <> resource.create <> resource.settings)
    Just _ -> pure ()
  unless (K.null resource.settings) $ write api "PATCH" path resource.settings
  get api path >>= maybe (fail "waiting for replication") pure

repoPath :: String -> String -> String
repoPath owner name = "/repos/" ++ segment owner ++ "/" ++ segment name

repos :: Api -> Bool -> String -> Named Resource -> IO (Named Int)
repos api org owner = M.traverseWithKey $ \name r -> do
  let target = (if org then "/orgs/" else "/admin/users/") ++ segment owner ++ "/repos"
  repo <- ensure api (repoPath owner name) target (K.fromList [("name", toJSON name)]) r
  field "id" repo

repositoryPaths :: Plan -> [(String, Resource)]
repositoryPaths plan =
  [ (repoPath owner name, repo)
  | (owner, declared) <- M.toList (M.map (.repositories) plan.organizations) ++ M.toList (M.map (.repositories) plan.users),
    (name, repo) <- M.toList declared
  ]

-- Forgejo exposes no immutable ID for a secret or variable. An owned name
-- belongs to the specific organization or repository we wrote it into.
syncActions :: Api -> Record -> IO (Maybe (Named ActionNames))
syncActions api old = do
  let known = fromMaybe M.empty old.actionNames
      organizations = [("/orgs/" ++ segment name, org.profile) | (name, org) <- M.toList api.plan.organizations]
      scopes = organizations ++ repositoryPaths api.plan
  managed <- forM scopes $ \(path, resource) -> do
    let key = T.unpack (T.toLower (T.pack path))
        previous = M.lookup key known
        incoming = fromMaybe (Actions M.empty M.empty) resource.actions
        parentId = do
          owner <- get api path >>= maybe (fail ("missing Actions owner " ++ path)) pure
          when ("/repos/" `isPrefixOf` path && K.lookup "has_actions" owner /= Just (Bool True)) $
            fail ("enable Actions at " ++ path ++ " before managing secrets or variables")
          field "id" owner
        collection kind = path ++ "/actions/" ++ kind
        target kind name = collection kind ++ "/" ++ segment name
        readSecret name file = do
          raw <- credential file >>= B.readFile
          case decodeUtf8' raw of
            Right value | not (T.null value) -> pure value
            _ -> fail ("Actions secret " ++ name ++ " at " ++ path ++ " needs nonempty UTF-8 text")
    if isNothing previous && isNothing resource.actions
      then pure Nothing
      else do
        ident <- parentId
        let before = fromMaybe (ActionNames ident S.empty S.empty) previous
            after = ActionNames ident (M.keysSet incoming.secrets) (M.keysSet incoming.variables)
            -- A rollback after a failed request must not delete a later
            -- name the operator still owns. Adopt matches at final commit.
            claim secrets variables = remember api $ \r ->
              let records = fromMaybe M.empty r.actionNames
                  names = M.findWithDefault before key records
                  updated = ActionNames ident (names.secrets <> secrets) (names.variables <> variables)
               in r {actionNames = Just (M.insert key updated records)}
            install :: B.ByteString -> String -> Object -> IO () -> IO ()
            install verb endpoint body adopt = do
              prior <- readIORef api.ownership
              reply@(code, _) <- send api verb endpoint body adopt
              -- Only this process writes the receipt. Undo its tentative
              -- claim even if a newer declaration arrived during the call.
              -- A lost response or server error may follow a committed write.
              when (code `elem` [400, 401, 403, 404, 409, 422]) $ do
                claimed <- readIORef api.ownership
                when (claimed /= prior) $ saveOwnership api prior
              void $ checked verb endpoint reply
            retire kind owned wanted = do
              let omitted = owned S.\\ wanted
              replies <- forM (S.toList omitted) $ \name -> do
                observed <- parentId
                fresh <- current api.runtime
                unless (withdraw fresh (S.member name owned) (S.member name wanted) True before.parent observed) $
                  fail ("stale Actions removal at " ++ path)
                let endpoint = target kind name
                result <- send api "DELETE" endpoint K.empty (pure ())
                case result of
                  (404, _) -> pure Nothing
                  reply -> checked "DELETE" endpoint reply
              -- A retry can find a name already gone. A 404 for the
              -- whole collection instead must leave ownership intact.
              when (any isNothing replies) $ do
                present <- S.fromList <$> (pages api (collection kind) >>= mapM (field "name"))
                unless (S.disjoint omitted present) $ fail ("failed Actions removal at " ++ path)
        unless (before.parent == ident) $ fail ("Actions owner changed at " ++ path)
        values <- M.traverseWithKey readSecret incoming.secrets
        -- Secrets cannot be read back. PUT creates or replaces the value.
        forM_ (M.toList values) $ \(name, value) -> do
          install "PUT" (target "secrets" name) (K.singleton "data" (String value)) $
            unless (S.member name before.secrets) $
              claim (S.singleton name) S.empty
        unless (M.null incoming.variables) $ do
          existing <- M.fromList <$> (pages api (collection "variables") >>= mapM (\row -> (,) <$> field "name" row <*> field "data" row))
          forM_ (M.toList incoming.variables) $ \(name, value) -> do
            let actual = M.lookup name existing
            unless (actual == Just (T.replace "\r\n" "\n" value)) $
              install (if isNothing actual then "POST" else "PUT") (target "variables" name) (K.singleton "value" (String value)) $
                unless (S.member name before.variables) $
                  claim S.empty (S.singleton name)
        retire "variables" before.variables after.variables
        retire "secrets" before.secrets after.secrets
        pure ((key, after) <$ resource.actions)
  let retained = M.fromList (catMaybes managed)
  pure (if M.null retained then Nothing else Just retained)

identity :: Object -> IO Identity
identity u = Identity <$> field "id" u <*> field "source_id" u <*> field "login_name" u

userPath :: String -> String
userPath name = "/admin/users/" ++ segment name

updateAccount :: Api -> String -> Identity -> Object -> IO ()
updateAccount api name account settings = do
  record <- readIORef api.ownership
  -- Only undo a suspension that we imposed. An operator can suspend a
  -- current team member without waiting for a deployment.
  let blocked = fromMaybe S.empty record.offboarded
      restore = S.member account.uid blocked
      changes = if restore then settings <> K.fromList [("active", Bool True), ("prohibit_login", Bool False)] else settings
  unless (K.null changes) $ write api "PATCH" (userPath name) changes
  when restore $ remember api $ \r -> r {offboarded = Just (S.delete account.uid blocked)}

provision :: Api -> Maybe Int -> Named Object -> Named Identity -> String -> User -> IO Identity
provision api provider existing known name user = do
  let expected = case user.subject of
        Nothing -> (Just 0, "")
        Just sub -> (provider, sub)
  u <- case M.lookup name existing of
    Nothing -> do
      when (M.member name known || isJust user.existingId) $ fail "managed account missing or renamed"
      password <- forM user.password $ \key -> do
        value <- credential key >>= T.readFile
        pure (String (T.dropWhileEnd (\c -> c == '\n' || c == '\r') value))
      let credentials = maybe (K.fromList [("source_id", toJSON provider), ("login_name", toJSON user.subject)]) (K.singleton "password") password
      request api "POST" "/admin/users" (K.fromList [("username", toJSON name)] <> credentials <> user.profile.create <> user.profile.settings <> K.fromList [("must_change_password", Bool False)]) >>= maybe (fail "user creation failed") as
    Just u -> do
      -- A self-registered account can match both the login and email.
      when (isJust user.password && M.notMember name known) $
        fail ("unmanaged local account " ++ name ++ ": verify its identity and set existingId to adopt it")
      pure u
  actual <- identity u
  forM_ user.existingId $ \i -> unless (actual.uid == i) $ fail "local account ID differs"
  unless ((Just actual.source, actual.subject) == expected && maybe True (== actual) (M.lookup name known)) $ fail "account identity changed"
  remember api $ \r -> r {accounts = M.insert name actual r.accounts}
  updateAccount api name actual user.profile.settings
  void $ repos api False name user.repositories
  pure actual

held :: Api -> String -> Key -> IO [(String, Int)]
held api path key = pages api path >>= mapM (\row -> (,) <$> field key row <*> field "id" row)

grantPath :: String -> String -> String
grantPath path name = path ++ "/" ++ intercalate "/" (map (segment . T.unpack) (T.splitOn "/" (T.pack name)))

-- Returns the grants as they were read last.
admit :: Api -> String -> Key -> Named Int -> IO [(String, Int)]
admit api path key wanted = do
  before <- held api path key
  let missing = filter (`notElem` before) (M.toList wanted)
  forM_ missing $ \(name, _) -> write api "PUT" (grantPath path name) K.empty
  actual <- if null missing then pure before else held api path key
  unless (all (`elem` actual) (M.toList wanted)) $ fail "waiting for grants"
  pure actual

dismiss :: Api -> String -> Key -> Bool -> Named Int -> Maybe [Int] -> IO ()
dismiss api path key owners wanted previous = do
  actual <- held api path key
  forM_ actual $ \(name, i) -> do
    let target = grantPath path name
        managed = maybe True (i `elem`) previous
        keep = i `elem` M.elems wanted
        safe = not owners || not (M.null wanted)
    when (managed && not keep) $ do
      row <- get api target >>= maybe (fail "waiting for replication") pure
      observed <- field "id" row
      fresh <- current api.runtime
      unless (withdraw fresh managed keep safe (toInteger i) observed) $ fail "stale or unsafe grant removal"
      write api "DELETE" target K.empty
      remaining <- get api target
      when (isJust remaining) $ fail "waiting for withdrawal"

-- Nothing is removed before the additions are read back. A newly added owner
-- must already be visible, even if the API call reached a different replica.
sync :: Api -> String -> Key -> Bool -> Named Int -> Maybe [Int] -> IO ()
sync api path key owners wanted previous = do
  void $ admit api path key wanted
  dismiss api path key owners wanted previous

combineGrants :: Grants -> Grants -> Grants
combineGrants new old =
  Grants
    new.teamId
    (new.members `union` old.members)
    (new.repositories `union` old.repositories)
    (Just (fromMaybe [] new.awaiting `union` fromMaybe [] old.awaiting))

allRepositories :: Key
allRepositories = "includes_all_repositories"

apply :: Api -> Maybe Int -> Record -> IO Record
apply api provider old = do
  let plan = api.plan
  self <- get api "/user" >>= maybe (fail "missing provisioning administrator") pure
  admin <- field "id" self
  unless (K.lookup "login" self == Just (String "idr-admin")) $ fail "provisioning administrator renamed"
  existing <- M.fromList <$> (pages api "/admin/users" >>= mapM (\u -> (,u) <$> field "login" u))
  explicit <- M.traverseWithKey (provision api provider existing old.accounts) plan.users
  let roster = maybe M.empty (\i -> M.map (i,) plan.population) provider
      match name (source, email) = case M.lookup name existing of
        Nothing -> pure Nothing
        Just row -> do
          ident <- identity row
          address <- field "email" row
          let matches = maybe (address == email) (== ident) (M.lookup name old.accounts)
          pure $ if ident.source == source && not (T.null ident.subject) && matches then Just ident else Nothing
  seen <- M.mapMaybe id <$> M.traverseWithKey match (roster <> old.pending)
  let known = old.accounts <> seen
      desired = M.keysSet plan.users <> M.keysSet roster
      approved = explicit <> M.intersection seen roster
      resolve name = case M.lookup name approved of
        Just i -> pure $ Just (name, i.uid)
        Nothing | M.member name roster -> pure Nothing
        Nothing -> case M.lookup name existing of
          Just u -> Just . (name,) <$> field "id" u
          Nothing -> fail ("unknown member " ++ name)
  let pending = roster `M.difference` approved
  remember api $ \r -> r {accounts = r.accounts <> seen, pending = pending <> r.pending}
  forM_ (M.toList (approved `M.difference` explicit)) $ \(name, i) -> updateAccount api name i K.empty
  let fallback = M.singleton "idr-admin" admin
  groups <- forM (M.toList plan.organizations) $ \(org, o) -> do
    let path = "/orgs/" ++ segment org
    void $ ensure api path "/orgs" (K.fromList [("username", toJSON org)]) o.profile
    available <- repos api True org o.repositories
    teams <- pages api (path ++ "/teams")
    M.fromList
      <$> forM
        (M.toList o.teams)
        ( \(name, t) -> do
            let key = org ++ "/" ++ name
                body = K.fromList [("name", toJSON name)] <> t.profile.settings
                owners = name == "Owners"
            row <- case find (\r -> K.lookup "name" r == Just (toJSON name)) teams of
              Just r -> pure r
              Nothing -> do
                when (M.member key old.grants) $ fail "managed team missing or renamed"
                request api "POST" (path ++ "/teams") (body <> t.profile.create) >>= maybe (fail "missing team") as
            i <- field "id" row
            let endpoint = "/teams/" ++ show i
                membership = endpoint ++ "/members"
                automatic = owners || K.lookup allRepositories (body <> row) == Just (Bool True)
            when (maybe False (\g -> g.teamId /= i) (M.lookup key old.grants)) $ fail "team identity changed"
            users <- M.fromList . catMaybes <$> mapM resolve t.members
            let members = if owners && M.null users then fallback else users
            targets <- fmap M.fromList $ forM (if automatic then [] else t.repositories) $ \repo -> do
              rid <- maybe (get api ("/repos/" ++ org ++ "/" ++ repo) >>= maybe (fail "unknown repository") (field "id")) pure (M.lookup repo available)
              pure (org ++ "/" ++ repo, rid)
            -- Forgejo can add these members at first login between deployments.
            let awaiting = filter (\member -> M.member member pending) t.members
                grant = Grants i (M.elems members) (M.elems targets) (Just awaiting)
            remember api $ \r -> r {grants = M.insertWith combineGrants key grant r.grants}
            if owners
              then sync api membership "login" True members Nothing
              else do
                -- Those who leave must not get what the team gains, nor those
                -- who join what it loses, also when a step in between fails.
                dismiss api membership "login" False members Nothing
                -- A permission alone would leave the units at their old levels.
                levels <- M.filter (/= String "none") <$> (field "units_map" row :: IO (Named Value))
                let units = if any (`K.member` body) ["units", "units_map"] then M.empty else levels
                    leveled = case K.lookup "permission" body of
                      Just level | any (/= level) units -> K.insert "units" (toJSON $ M.keys units) body
                      _ -> body
                -- Forgejo ignores a scope change without permission. Repeating
                -- an unchanged true flag makes it scan every repository.
                let patch
                      | K.lookup allRepositories row == Just (Bool automatic) = K.delete allRepositories leveled
                      | otherwise = leveled <> K.filterWithKey (\k _ -> k == "permission") row
                updated <- request api "PATCH" endpoint patch >>= maybe (fail "missing team") as
                unless (K.lookup allRepositories updated == Just (Bool automatic)) $ fail "team repository scope did not apply"
                unless automatic $ sync api (endpoint ++ "/repos") "full_name" False targets Nothing
                final <- admit api membership "login" members
                -- A lagging replica can have hidden a member from the removal.
                unless (all ((`elem` M.elems members) . snd) final) $ fail ("undeclared member in team " ++ key)
            pure (key, grant)
        )
  let grants = M.unions groups
  let retained = S.fromList [g.teamId | g <- M.elems grants]
  forM_ (M.elems old.grants) $ \g -> unless (S.member g.teamId retained) $ do
    let endpoint = "/teams/" ++ show g.teamId
    get api endpoint
      >>= mapM_
        ( \row -> do
            let owners = K.lookup "permission" row == Just (String "owner")
                joined = [i.uid | name <- fromMaybe [] g.awaiting, Just i <- [M.lookup name known]]
            sync api (endpoint ++ "/members") "login" owners (if owners then fallback else M.empty) (Just (joined ++ g.members))
            unless (owners || K.lookup allRepositories row == Just (Bool True)) $ sync api (endpoint ++ "/repos") "full_name" False M.empty (Just g.repositories)
        )
  -- The Owners team has its replacement before the old login is disabled.
  let disabled = M.fromList [(i.uid, i) | i <- M.elems (M.withoutKeys known desired)]
      wanted = S.fromList [i.uid | i <- M.elems approved]
  forM_ (M.toList existing) $ \(name, row) -> do
    actual <- identity row
    forM_ (M.lookup actual.uid disabled) $ \i -> do
      fresh <- current api.runtime
      let sameSource = i.source == actual.source && i.subject == actual.subject
          path = "/users/" ++ segment name
      when (K.lookup "prohibit_login" row /= Just (Bool True) && withdraw fresh sameSource (S.member actual.uid wanted) (actual.uid /= admin) (toInteger i.uid) (toInteger actual.uid)) $ do
        observed <- traverse identity =<< get api path
        unless (observed == Just i) $ fail "account identity changed"
        write api "PATCH" (userPath name) (K.fromList [("active", Bool False), ("prohibit_login", Bool True)])
        when (K.lookup "active" row == Just (Bool True)) $
          remember api $
            \r -> r {offboarded = Just (S.insert actual.uid (fromMaybe S.empty r.offboarded))}
        check <- get api path
        unless ((check >>= K.lookup "prohibit_login") == Just (Bool True)) $ fail "waiting for offboarding"
  -- Withdraw stale access before publishing workflow credentials.
  forM_ (repositoryPaths plan) $ \(path, r) -> forM_ r.branchProtections (BranchProtection.apply (request api) segment path)
  actionNames <- syncActions api old
  stamp <- floor <$> getPOSIXTime
  record <- readIORef api.ownership
  pure record {appliedAt = stamp, pending = pending, grants = grants, actionNames = actionNames}

attempt :: IO a -> IO (Maybe a)
attempt action = catch (Just <$> action) $ \(e :: SomeException) -> do
  -- HTTP exceptions include the Authorization header and command output
  -- can contain the bootstrap password.
  hPutStrLn stderr $ case fromException e of
    Just err | isUserError err -> ioeGetErrorString err
    _ -> "Forgejo unavailable"
  pure Nothing

main :: IO ()
main = do
  (path : forge : primary : web : metrics : gate) <- getArgs
  plan <- load path
  let rt = Runtime forge primary gate
      report failed stamp =
        atomic metrics $
          L.fromStrict $
            B.pack $
              "idr_forgejo_apply_failing " ++ (if failed then "1" else "0") ++ "\nidr_forgejo_apply_last_success_seconds " ++ show stamp ++ "\n"
      retry action = attempt action >>= maybe (threadDelay 5000000 >> retry action) pure
  let readState = do
        stored <- doesFileExist "ownership.json"
        old <- if stored then load "ownership.json" else pure (Record 1 0 M.empty M.empty M.empty Nothing Nothing)
        unless (old.version == 1) $ fail "unknown ownership record"
        pure old
  previous <- attempt readState
  report True (maybe 0 (\r -> r.appliedAt) previous)
  -- Forgejo promotes the first signup on an empty installation. Establish
  -- the private administrator before opening HTTP or SSH for the first time.
  token <- retry (bootstrap rt)
  providers <- if M.null plan.sources then pure (Just Nothing) else attempt (configure rt plan)
  (_, _, _, server) <- createProcess (proc forge ["--config", web, "web"])
  _ <- forkIO $ case providers of
    Nothing -> do
      void $ retry (configure rt plan)
      -- Forgejo registers OAuth providers at startup.
      terminateProcess server
    Just provider -> do
      manager <- newManager (managerSetProxy noProxy defaultManagerSettings)
      retry $ do
        old <- readState
        guardWrite rt
        ownership <- newIORef old
        next <- apply (Api manager plan token rt ownership) provider old
        guardWrite rt
        atomic "ownership.json" (encode next)
        report False next.appliedAt
  waitForProcess server >>= exitWith
