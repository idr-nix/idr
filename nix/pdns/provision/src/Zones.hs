module Zones (Declaration, apply, readDeclaration) where

import Control.Exception (catch)
import Control.Monad (forM, unless, void, when)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BS
import Data.Either (partitionEithers)
import Data.IORef (IORef, modifyIORef')
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import IDR.Common.Log (describe, trySync)
import Network.HTTP.Client qualified as Http
import Network.HTTP.Types (Method, hAccept, hContentType, statusCode)
import Records qualified

-- A zone's creation parameters are never applied as updates.
data Zone
  = Secondary [Text]
  | Served
      { creation :: Maybe Value,
        requestedKind :: Maybe Text,
        sign :: Bool,
        defaultRectify :: Bool,
        records :: Value
      }

type Declaration = Map Text Zone

zone :: Text -> Object -> Parser Zone
zone name fields = do
  kind <- fields .:? "kind" .!= ("Native" :: Text)
  servers <- fields .:? "nameservers" .!= []
  primaries <- fields .:? "primaries" .!= []
  sign <- fields .:? "dnssec" .!= False
  sets <- fields .: "rrsets"
  either fail pure (Records.validate name sets)
  case kind of
    "Slave" -> do
      unless
        (not (null primaries) && null servers && sets == object [] && not sign)
        (fail "Give a secondary zone primaries only")
      pure (Secondary primaries)
    _ -> do
      unless
        (kind `elem` ["Native", "Master"] && null primaries)
        (fail "Only secondary zones take primaries")
      creation <- case servers of
        [] -> do
          when sign (fail "DNSSEC at creation requires nameservers")
          pure Nothing
        primary : _ -> do
          defaultSOA <- fields .:? "useDefaultSOA" .!= False
          -- PowerDNS's built-in SOA names a.misconfigured.dns.server.invalid.
          let contact = if name == "." then "hostmaster." else "hostmaster." <> name
              content = T.unwords [primary, contact, "0 10800 3600 604800 3600"]
              soa =
                object
                  [ "name" .= name,
                    "type" .= String "SOA",
                    "ttl" .= (3600 :: Int),
                    "records" .= [object ["content" .= content, "disabled" .= False]]
                  ]
          pure $
            Just $
              object $
                ["name" .= name, "kind" .= kind, "nameservers" .= servers, "soa_edit_api" .= String "INCREASE"]
                  ++ ["rrsets" .= [soa] | not defaultSOA]
                  ++ ["dnssec" .= True | sign]
                  ++ ["api_rectify" .= True | sign]
      defaultRectify <- fields .:? "defaultRectify" .!= True
      let requestedKind = if null servers && kind == "Native" then Nothing else Just kind
      pure (Served creation requestedKind sign defaultRectify sets)

readDeclaration :: FilePath -> IO Declaration
readDeclaration path = do
  fields <- either fail pure =<< eitherDecodeFileStrict' path
  either fail pure (parseEither (Map.traverseWithKey zone) fields)

-- The API uses =XX for special characters in zone IDs, including the root.
zonePath :: Text -> ByteString
zonePath name = "/" <> if name == "." then "=2E" else encodeUtf8 (T.replace "/" "=2F" (T.replace "_" "=5F" name))

type Request = Method -> ByteString -> Value -> IO (Maybe Value)

reconcile :: Request -> Text -> Zone -> IO [Text]
reconcile request name wanted = do
  let path = zonePath name
      require = maybe (fail "Missing PowerDNS response") pure
      create = (>>= require) . request "POST" ""
      field key = either fail pure . parseEither (withObject "zone" (.: key))
  doc <-
    request "GET" path Null >>= \case
      Just obj -> pure obj
      Nothing -> case wanted of
        Served {creation} -> maybe (fail "Zone missing and no nameservers for creation") create creation
        Secondary addresses ->
          create $
            object
              ["name" .= name, "kind" .= String "Slave", "masters" .= addresses, "nameservers" .= ([] :: [Text])]
  kind <- field "kind" doc :: IO Text
  case wanted of
    Secondary addresses -> do
      unless (kind == "Slave") (fail "Expected secondary zone")
      masters <- field "masters" doc
      pure [name <> " has different primaries" | addresses /= masters]
    Served {requestedKind, sign, defaultRectify, records} -> do
      unless (kind `elem` ["Native", "Master"]) (fail "Can only manage records in native or primary zones")
      signed <- field "dnssec" doc
      (patches, drift) <- either fail pure (Records.plan name records doc)
      unless (null patches) $ do
        serial <- field "soa_edit_api" doc :: IO Text
        when (T.null serial) (fail "Set SOA-EDIT-API before changing records")
        when signed $ do
          -- The zone's api_rectify field is false both for an explicit
          -- opt-out and when the server-wide default applies.
          metadata <- request "GET" (path <> "/metadata") Null >>= require
          let entry o = (,) <$> o .: "kind" <*> o .: "metadata"
          meta <- either fail pure (parseEither (\v -> parseJSON v >>= mapM entry) metadata) :: IO [(Text, [Text])]
          let rectify = maybe defaultRectify (== ["1"]) (lookup "API-RECTIFY" meta)
          unless (rectify && lookup "PRESIGNED" meta == Nothing) $
            fail "Cannot edit a signed zone without live signing and API rectification"
        void (request "PATCH" path (object ["rrsets" .= patches]))
      pure $
        drift
          ++ [name <> " has a different kind" | maybe False (/= kind) requestedKind]
          ++ [name <> " is unsigned" | sign && not signed]

apply :: Http.Manager -> Http.Request -> IORef Int -> IORef Int -> IO () -> Declaration -> IO [Text]
apply manager base requests writes guardWrite desired = do
  let request method path body = do
        let req =
              base
                { Http.path = "/api/v1/servers/localhost/zones" <> path,
                  Http.method = method,
                  Http.redirectCount = 0,
                  Http.requestBody = if method == "GET" then mempty else Http.RequestBodyLBS (encode body),
                  Http.requestHeaders = [(hAccept, "application/json"), (hContentType, "application/json")] ++ Http.requestHeaders base
                }
            label = "PowerDNS " <> BS.unpack method <> " " <> BS.unpack path
        when (method /= "GET") (guardWrite >> modifyIORef' writes (+ 1))
        modifyIORef' requests (+ 1)
        -- HTTP exceptions include the API key.
        response <- catch (Http.httpLbs req manager) $ \(_ :: Http.HttpException) -> fail (label <> " failed")
        case statusCode (Http.responseStatus response) of
          404 | method == "GET" -> pure Nothing
          204 | method == "PATCH" -> pure Nothing
          n | n >= 200 && n < 300 -> Just <$> either fail pure (eitherDecode (Http.responseBody response))
          n -> fail (label <> " returned HTTP " <> show n)
  results <- forM (Map.toList desired) $ \(name, spec) -> do
    result <- trySync (reconcile request name spec)
    pure (either (Left . ((T.unpack name <> ": ") <>) . describe) Right result)
  let (errors, drift) = partitionEithers results
  unless (null errors) $ fail (unlines errors)
  pure (concat drift)
