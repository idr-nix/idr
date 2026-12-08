-- Kamailio's tables, from the configuration and what the mesh and DNS say
-- now.
module IDR.Sip.Supervisor.Render
  ( render,
    unregister,
    apply,
    secretOf,
    stagedFile,
    allTables,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, unless, when)
import Data.ByteString qualified as BS
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import IDR.Common.File (Durability (Atomic), privateFile, readOptionalFile, write)
import IDR.Common.Log (logLine)
import IDR.Sip.Network
import IDR.Sip.Stored (cached, store)
import IDR.Sip.Supervisor.Base
import IDR.Sip.Supervisor.Gateway
import IDR.Sip.Supervisor.Lookup
import IDR.Sip.Supervisor.Oidc
import IDR.Sip.Supervisor.Rpc
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))

-- The tables that Kamailio loads by RPC.
allTables :: [Text]
allTables = ["routes", "parties", "secrets", "instances", "address", "rtpengine", "dispatcher.list", "uacreg"]

-- The copy of a secret that Kamailio reads, by its source.
stagedFile :: Paths -> FilePath -> IO (Maybe FilePath)
stagedFile at source = do
  listed <- fromMaybe BS.empty <$> readOptionalFile (runtime at </> "secrets-map")
  pure $ case [name | line <- T.lines (TE.decodeUtf8 listed), (from, name) <- [T.breakOn " " line], from == T.pack source, not (T.null name)] of
    name : _ -> Just (runtime at </> "secrets" </> T.unpack (T.drop 1 name))
    [] -> Nothing

-- A secret's text, by its source.
secretOf :: Paths -> Maybe FilePath -> IO (Maybe Text)
secretOf _ Nothing = pure Nothing
secretOf at (Just source) = do
  file <- stagedFile at source
  content <- maybe (pure Nothing) readOptionalFile file
  pure (T.dropWhileEnd (== '\n') . TE.decodeUtf8 <$> content)

-- An entry of one of the hash tables: of entries with the same key the last
-- counts, and those without a value are left out.
data Entry' = Entry' Table Text (Maybe Text)

data Table = Parties | Routes | Secrets | Instances deriving (Eq)

htable :: [Entry'] -> Table -> Text
htable entries table =
  dbTable
    "id(int,auto) key_name(str) key_type(int) value_type(int) key_value(str) expires(int)"
    [ [Just (T.pack (show number)), Just name, Just "0", Just "0", Just value, Just "0"]
    | (number, (name, value)) <- zip [1 :: Int ..] (Map.toList (Map.mapMaybe present (Map.fromList [(name, value) | Entry' of' name value <- entries, of' == table])))
    ]
  where
    present value = if value == Just "" then Nothing else value

entriesOf :: Table -> Text -> [(Text, Maybe Text)] -> [Entry']
entriesOf table prefix' values = [Entry' table (prefix' <> name) value | (name, value) <- values]

one :: Bool -> Maybe Text
one flag = if flag then Just "1" else Nothing

shown :: (Show a) => a -> Text
shown = T.pack . show

-- Ends the registrations that this instance makes no longer, or with another
-- Contact, and lets them complete before the table without them is loaded.
-- Those of `waiting`, whose lease this instance does not hold now, only stop
-- being renewed: a lease that etcd loses for a moment comes back before the
-- provider's registration expires, and the provider keeps sending calls to
-- this instance, which takes them, until then. Remembers the Contact of each
-- registration in the table.
unregister :: Paths -> Map Text Text -> [Text] -> IO ()
unregister at contacts waiting = do
  let file = runtime at </> "registered.json"
  previous <- fromMaybe Map.empty <$> cached file
  let ended = [registered | (registered, contact) <- Map.toList previous, Map.lookup registered contacts /= Just (contact :: Text), registered `notElem` waiting]
  forM_ ended $ \registered -> rpc at ["uac.reg_unregister", "l_uuid", "s:" <> registered]
  unless (null ended) (threadDelay 2000000)
  store file contacts

-- Writes the tables, and returns the names of those that changed.
render :: Paths -> FilePath -> Network -> IO [Text]
render at directory network = do
  gateway <- settings directory
  let db = runtime at </> "db"
      secretText = secretOf at
  createDirectoryIfMissing True db
  -- Every lookup of this refresh at once, and before the leases are read:
  -- of trunk sets without sources, of providers and of registrars.
  let asked = map registrarNames (Map.elems (registrations gateway))
      looked = [(name, srv set) | set <- Map.elems (sets gateway), Just name <- [setHost set, provider set]]
  seen <- lookAll (concatMap snd looked ++ concatMap fst asked) (map fst looked ++ concatMap snd asked)
  remembered <- fromMaybe Map.empty <$> cached (runtime at </> "resolved.json") :: IO (Map Text [Text])
  let addressesOf name records = setAddresses seen remembered (Just name) records
  let resolved' = Map.union (Map.unions [snd (addressesOf name records) | (name, records) <- looked]) remembered
  when (resolved' /= remembered) $ store (runtime at </> "resolved.json") resolved'
  targets <- fromMaybe Map.empty <$> cached (runtime at </> "registrars.json") :: IO (Map Text Target)
  found <- forM (Map.toList (apps gateway)) $ \(named, app) -> (,) named <$> instances named app
  ofApps <- forM (Map.toList (apps gateway)) $ \(named, app) -> do
    secret' <- if isJust (appAuthUser app) then secretText (appPassword app) else pure Nothing
    let listed = fromMaybe [] (lookup named found)
    pure $
      entriesOf Parties (named <> ":") (passed (appRaw app) ["set", "port", "transport", "addresses", "media", "accepts", "convert", "t38", "pings", "maxCalls", "record", "authUser"] ++ [("network", Just (prefix app <> "/96"))])
        ++ [Entry' Secrets (named <> ":gateway") secret' | isJust (appAuthUser app)]
        ++ [Entry' Instances (named <> ":n") (Just (shown (length listed)))]
        ++ concat
          [ [ Entry' Instances (named <> ":" <> shown position) (Just (uri found')),
              Entry' Instances (named <> ":" <> shown position <> ":w") (Just (shown (weight found'))),
              -- Calls that an instance makes count for it.
              Entry' Parties (named <> ":instance:" <> canonical (address found')) (Just (uri found'))
            ]
          | (position, found') <- zip [0 :: Int ..] listed
          ]
  ofTrunks <- forM (Map.toList (trunks gateway)) $ \(named, trunk) -> do
    secret' <- if isJust (trunkAuthUser trunk) then secretText (trunkPassword trunk) else pure Nothing
    pure $
      entriesOf
        Parties
        (named <> ":")
        ( passed (trunkRaw trunk) ["app", "host", "uriHost", "requestUriDomain", "identityDomain", "sources", "port", "transport", "in", "out", "media", "accepts", "codecs.both", "codecs.pass", "codecs.convert", "t38", "dtmf", "fromUser", "callerId", "pings", "maxCalls", "checks", "record", "authUser", "realm", "set"]
            ++ [("outboundNumbers", one (not (null (outboundNumbers trunk))))]
        )
        ++ [Entry' Routes ("out:" <> trunkApp trunk <> ":" <> fromMaybe "" (trunkDomain trunk)) (Just named) | out trunk]
        -- The numbers and prefixes that the application may call through it.
        ++ [Entry' Routes ("allow:" <> named <> ":" <> number) (Just "1") | number <- outboundNumbers trunk]
        ++ [Entry' Secrets (named <> ":trunk") secret' | isJust (trunkAuthUser trunk)]
  -- The trunks whose servers Kamailio checks, one row each.
  let checked = [named | (named, trunk) <- Map.toList (trunks gateway), checks trunk]
      ofChecks = Entry' Parties "checks:n" (Just (shown (length checked))) : [Entry' Parties ("checks:" <> shown position) (Just named) | (position, named) <- zip [0 :: Int ..] checked]
  ofSets <- forM (Map.toList (sets gateway)) $ \(named, set) -> do
    provided <- case provider set of
      Just registrar' -> pure (Just (T.intercalate ";" (fst (addressesOf registrar' (srv set)))))
      Nothing -> pure Nothing
    -- The dispatcher sets of the applications that the set's calls go to,
    -- which its OPTIONS find up while one has an instance that takes calls.
    let applications = catMaybes [appSet <$> Map.lookup app (apps gateway) | app <- nub (catMaybes [trunkApp <$> Map.lookup trunk (trunks gateway) | trunk <- inbound set])]
    pure $
      entriesOf Parties ("set:" <> named <> ":") [("calledNumber", calledNumber set), ("open", one (open set)), ("provider", provided), ("apps:n", Just (shown (length applications)))]
        ++ [Entry' Routes ("in:" <> named <> ":" <> number) (Just trunk) | (number, trunk) <- Map.toList (numbers set)]
        ++ [Entry' Parties ("set:" <> named <> ":apps:" <> shown position) (Just application) | (position, application) <- zip [0 :: Int ..] applications]
  ofClients <- forM (Map.toList (clients gateway)) $ \(named, client) -> do
    let at' = clientDomain client
    authenticated <- case authentication client of
      Nothing -> pure []
      Just auth -> do
        -- Authenticated users: their passwords or hashes, and where they
        -- register.
        ofUsers <- forM (Map.toList (authUsers auth)) $ \(name, credentials) -> do
          value <- maybe (secretText (secret credentials)) (pure . Just) (text credentials)
          pure $
            [Entry' Secrets (named <> ":u:" <> name) value, Entry' Parties (named <> ":ha1:" <> name) (one (hashed credentials))]
              ++ concat
                [ Entry' Routes ("to:" <> at' <> ":" <> name) (Just named)
                    -- Its numbers, at which the application calls it too.
                    : concat [[Entry' Routes ("to:" <> at' <> ":" <> number) (Just named), Entry' Routes ("as:" <> at' <> ":" <> number) (Just name)] | number <- credentialNumbers credentials]
                | registration client
                ]
        -- Users of tokens, whoever they name, and the provider's keys by ID.
        ofTokens <- case oidc auth of
          Nothing -> pure []
          Just tokens -> do
            let provider' = T.take 16 (sha256 (TE.encodeUtf8 (issuer tokens)))
            keys <- oidcKeys at (issuer tokens)
            pure $
              entriesOf Parties (named <> ":") [("oidc", Just provider'), ("issuer", Just (issuer tokens)), ("audience", Just (audience tokens)), ("userClaim", Just (userClaim tokens))]
                ++ concat [[Entry' Parties ("key:" <> provider' <> ":" <> kid found') (Just (pem found')), Entry' Parties ("key:" <> provider' <> ":" <> kid found' <> ":alg") (Just (alg found'))] | found' <- keys]
                ++ [Entry' Routes ("to:" <> at' <> ":*") (Just named) | registration client]
        pure $
          entriesOf Parties (named <> ":") [("domain", Just at'), ("realm", Just (authRealm auth)), ("auth", Just "1"), ("digest", one (not (Map.null (authUsers auth)))), ("register", one (registration client))]
            ++ concat ofUsers
            ++ ofTokens
    pure $
      entriesOf Parties (named <> ":") (passed (clientRaw client) ["app", "transports", "sources", "media", "accepts", "codecs.both", "codecs.pass", "codecs.convert", "t38", "dtmf", "pings", "maxCalls"])
        ++ [Entry' Parties ("dom:" <> at') (Just named), Entry' Parties ("name:" <> at') (Just "1")]
        ++ [Entry' Routes ("cli:" <> at' <> ":" <> allowed) (Just named) | allowed <- if null (users client) then ["*"] else users client]
        ++ authenticated
  -- The gateway's names in its certificates, which clients may route through.
  let ofNames = [Entry' Parties ("name:" <> T.toLower name) (Just "1") | certificate <- certificates (tls gateway), name <- domains certificate] ++ [Entry' Parties ("name:" <> T.toLower name) (Just "1") | name <- Map.keys (tlsServers (tls gateway)), name /= "default"]
      ofEmergency = [Entry' Parties ("emergency:" <> number) (Just "1") | number <- emergencyNumbers gateway]
      -- Each party by a stable hash of its key, which Record-Route carries.
      ofHashes =
        concat
          [ [Entry' Parties (named <> ":hash") (Just digest), Entry' Parties ("hash:" <> digest) (Just named)]
          | named <- Map.keys (apps gateway) ++ Map.keys (trunks gateway) ++ Map.keys (clients gateway),
            let digest = T.take 12 (sha256 (TE.encodeUtf8 named))
          ]
  -- Sources: each application's addresses in group 1, each trunk set's in
  -- its own group.
  ofSources <- forM (Map.toList (sets gateway)) $ \(named, set) -> do
    let networks = maybe (sources set) (\name -> fst (addressesOf name (srv set))) (setHost set)
    pure
      [ [Just named, Just at', Just (if T.null mask then (if T.any (== ':') at' then "128" else "32") else T.drop 1 mask), Just "0", Just named]
      | written <- networks,
        let (at', mask) = T.breakOn "/" written
      ]
  -- Registrations: every instance takes calls to the addresses it registers,
  -- and the holder of an account's lease registers it.
  accounts <- forM (Map.toList (registrations gateway)) $ \(named, account) -> do
    registered <- registeredUser at (recovery gateway) named
    held <- holds named
    let (reached, kept) = registrar seen (public network) (Map.lookup named targets) account
        to = if held then reached else Nothing
    secret' <- secretText (password account)
    let over = if transport account == "udp" then "" else ";transport=" <> transport account
        local = to >>= \found' -> if T.any (== ':') (targetAddress found') then public6 (public network) else public4 (public network)
        advertised = listener (listeners gateway) (transport account)
        -- TCP and TLS have one default socket for each family, which for
        -- IPv6 is the mesh's.
        socket found' = case (link6 network, advertised) of
          (Just link, Just to') | transport account /= "udp", T.any (== ':') (targetAddress found') -> Just (transport account <> ":[" <> link <> "]:" <> shown to')
          _ -> Nothing
        -- Not while this host has no address of the registrar's family.
        row = case (to, local, secret') of
          (Just found', Just from, Just word)
            | word /= "" ->
                Just
                  ( registered,
                    bracket' from <> ":" <> maybe "" shown advertised <> over,
                    [ Just registered,
                      Just registered,
                      Just "gateway",
                      Just (user account),
                      Just (domain account),
                      realm account,
                      authUser account,
                      Just word,
                      Nothing,
                      Just ("sip:" <> bracket' (targetAddress found') <> ":" <> shown (targetPort found') <> over),
                      Just (shown (expires account)),
                      Just "0",
                      Just "0",
                      Just (bracket' from <> ":" <> maybe "" shown advertised <> over),
                      socket found'
                    ]
                  )
          _ -> Nothing
    pure
      ( [Entry' Routes ("reg:" <> registered) (accountSet account)]
          -- Over TLS, the registrar's certificate is checked for the host.
          ++ [Entry' Routes ("tls:" <> registered) (Just (host account)) | transport account == "tls"],
        row,
        [registered | not held],
        [(named, target') | held, Just target' <- [kept]]
      )
  let reached = Map.union (Map.fromList (concat [kept | (_, _, _, kept) <- accounts])) targets
  when (reached /= targets) $ store (runtime at </> "registrars.json") reached
  let rows = catMaybes [row | (_, row, _, _) <- accounts]
      uacreg = [Just (shown number) : columns | (number, (_, _, columns)) <- zip [1 :: Int ..] rows]
  -- After every lookup, those of trunk sources too, which come before the
  -- leases are read: until the table without them is loaded, the
  -- registrations that end here take no calls.
  unregister at (Map.fromList [(registered, contact) | (registered, contact, _) <- rows]) (concat [waiting | (_, _, waiting, _) <- accounts])
  let addresses' =
        [Just (shown number) : columns | (number, columns) <- zip [1 :: Int ..] ([[Just "1", Just (prefix app), Just "96", Just "0", Just named] | (named, app) <- Map.toList (apps gateway)] ++ concat ofSources)]
      entries = Entry' Parties "rtpset" (Just "0") : concat ofApps ++ concat ofTrunks ++ ofChecks ++ concat ofSets ++ concat ofClients ++ ofNames ++ ofEmergency ++ ofHashes ++ concat [routes | (routes, _, _, _) <- accounts]
      -- Instances checked over HTTP get their state from the supervisor,
      -- and take no calls before it has one.
      dispatcher =
        [ appSet app <> " " <> uri found' <> " " <> (if isJust (health app) then "1" else "8") <> " 0"
        | (named, listed) <- found,
          Just app <- [Map.lookup named (apps gateway)],
          found' <- listed
        ]
      row = map Just
      tables =
        [ ("version", dbTable "id(int,auto) table_name(str) table_version(int)" (map row [["1", "address", "6"], ["2", "htable", "2"], ["3", "rtpengine", "1"], ["5", "routes", "2"], ["6", "parties", "2"], ["7", "secrets", "2"], ["8", "instances", "2"], ["9", "uacreg", "5"]])),
          ("uacreg", dbTable "id(int,auto) l_uuid(str) l_username(str) l_domain(str) r_username(str) r_domain(str) realm(str,null) auth_username(str) auth_password(str) auth_ha1(str,null) auth_proxy(str) expires(int) flags(int) reg_delay(int) contact_addr(str) socket(str,null)" uacreg),
          -- Loaded in this order: what parties may do before the routes to
          -- them.
          ("secrets", htable entries Secrets),
          ("parties", htable entries Parties),
          ("instances", htable entries Instances),
          ("address", dbTable "id(int,auto) grp(int) ip_addr(str) mask(int) port(int) tag(str,null)" addresses'),
          ("routes", htable entries Routes),
          ("rtpengine", dbTable "id(int,auto) setid(int) url(str) weight(int) disabled(int) stamp(int)" [row ["1", "0", "udp:127.0.0.1:" <> shown ngPort, "1", "0", "0"]]),
          ("dispatcher.list", T.unlines dispatcher)
        ]
  -- Only changed tables are written, and their names returned.
  flip filterM' tables $ \(name, content) -> do
    let file = db </> T.unpack name
        bytes = TE.encodeUtf8 content
    previous <- readOptionalFile file
    when (previous /= Just bytes) $ do
      target <- privateFile file
      write Atomic (Just 0o600) target bytes
    pure (previous /= Just bytes)
  where
    filterM' check items = map fst <$> filterM check items

-- Loads changed tables into the Kamailio of a slot, and returns those it
-- could not load, as when a reload comes too soon after the previous one.
-- Its provider registrations are in its own directory.
apply :: Paths -> Slot -> [Text] -> IO [Text]
apply at slot changed = flip filterM (nub changed) $ \name -> case lookup name reloads of
  Nothing -> pure False
  Just command -> do
    -- It holds the accounts' passwords: for Kamailio's user alone.
    when (name == "uacreg") $ do
      table <- BS.readFile (runtime at </> "db" </> "uacreg")
      target <- privateFile (slotDirectory at slot </> "reg" </> "uacreg")
      write Atomic (Just 0o600) target table
    result <- rpcAt at slot command
    unless (succeeded result) $ logLine ("reloading " ++ T.unpack name ++ " failed: " ++ T.unpack (T.strip (errors result)))
    pure (not (succeeded result))
  where
    reloads =
      [ ("routes", ["htable.reload", "route"]),
        ("parties", ["htable.reload", "party"]),
        ("secrets", ["htable.reload", "secret"]),
        ("instances", ["htable.reload", "inst"]),
        ("address", ["permissions.addressReload"]),
        ("rtpengine", ["rtpengine.reload"]),
        ("dispatcher.list", ["dispatcher.reload"]),
        ("uacreg", ["uac.reg_reload"])
      ]
