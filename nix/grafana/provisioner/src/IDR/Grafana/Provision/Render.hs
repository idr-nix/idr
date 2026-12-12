-- | Dashboards as Grafana takes them: each input of a declaration becomes a
-- data source variable that offers the data sources bound to it, and a
-- dashboard refers to no data source that it does not declare.
module IDR.Grafana.Provision.Render
  ( render,
    check,
  )
where

import Control.Monad (forM, unless)
import Data.Aeson (FromJSON (..), Value (..), object, withObject, (.!=), (.:), (.:?), (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (parseEither)
import Data.ByteString.Lazy qualified as LBS
import Data.Either (partitionEithers)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.IO qualified as Text
import Data.Vector qualified as Vector
import IDR.Grafana.Provision.Json
import System.Exit (exitFailure)
import System.IO (stderr)

data Datasource = Datasource {uid :: Text, name :: Text, type' :: Text}

instance FromJSON Datasource where
  parseJSON = withObject "data source" $ \o -> Datasource <$> o .: "uid" <*> o .: "name" <*> o .: "type"

data Input = Input {bound :: [Text], label :: Maybe Text}

instance FromJSON Input where
  parseJSON = withObject "input" $ \o -> Input <$> o .:? "datasources" .!= [] <*> o .:? "label"

-- | A dashboard as Grafana's role declares it, with its bound inputs.
data Declared = Declared
  { dashboardUid :: Text,
    file :: FilePath,
    inputs :: Map Text Input,
    constants :: Map Text Text,
    rest :: Value
  }

instance FromJSON Declared where
  parseJSON value = flip (withObject "dashboard") value $ \o ->
    Declared
      <$> o .: "uid"
      <*> o .: "file"
      <*> o .:? "inputs" .!= Map.empty
      <*> o .:? "constants" .!= Map.empty
      <*> pure (dropFields ["file", "inputs", "constants"] value)

data Format = Classic | Resource Text

-- | The model of a dashboard, and the API version that takes it.
model :: Value -> Either Text (Format, Value)
model value = case textField "apiVersion" value of
  Just version
    | version `elem` ["dashboard.grafana.app/v2beta1", "dashboard.grafana.app/v2"] ->
        case (textField "kind" value, field "spec" value) of
          (Just "Dashboard", Just spec@(Object _)) -> Right (Resource version, spec)
          _ -> Left "a resource of dashboard.grafana.app has kind Dashboard and an object as spec"
    | otherwise -> Left ("its apiVersion " <> version <> " is neither dashboard.grafana.app/v2beta1 nor dashboard.grafana.app/v2; give the classic JSON model without apiVersion")
  Nothing -> case value of
    Object _ -> Right (Classic, value)
    _ -> Left "a dashboard is a JSON object"

apiVersionOf :: Format -> Text
apiVersionOf Classic = "dashboard.grafana.app/v1"
apiVersionOf (Resource version) = version

-- | A reference to a data source: its uid, name or variable, with the
-- plugin type that the reference states.
data Reference = Reference (Maybe Text) (Maybe Text)

references :: Value -> [Reference]
references (Object o) = here ++ concatMap references (KeyMap.elems o)
  where
    here = case KeyMap.lookup "datasource" o of
      Just (String text) -> [Reference (Just text) Nothing]
      Just (Object reference)
        | Just (String text) <- KeyMap.lookup "uid" reference -> [Reference (Just text) (typeOf reference)]
        | Just (String text) <- KeyMap.lookup "name" reference -> [Reference (Just text) (textField "group" (Object o))]
        | Just (String kind) <- KeyMap.lookup "type" reference -> [Reference Nothing (Just kind)]
      _ -> []
    typeOf reference = case KeyMap.lookup "type" reference of
      Just (String kind) -> Just kind
      _ -> Nothing
references (Array values) = concatMap references (Vector.toList values)
references _ = []

-- | The variable that a reference names, as `$name`, `${name}` or
-- `${name:format}`.
variableOf :: Text -> Maybe Text
variableOf text = case Text.stripPrefix "${" text of
  Just inner | Just body <- Text.stripSuffix "}" inner -> Just (Text.takeWhile (/= ':') body)
  _ -> Text.stripPrefix "$" text

-- | What Grafana itself provides.
builtins :: [Text]
builtins = ["grafana", "-- Grafana --", "-- Mixed --", "-- Dashboard --", "__expr__", "dashboard", "datasource"]

-- | The data source variables that the dashboard defines itself.
ownVariables :: Format -> Value -> [Text]
ownVariables Classic dashboard =
  [ name'
  | Just (Array list) <- [field "templating" dashboard >>= field "list"],
    variable <- Vector.toList list,
    textField "type" variable == Just "datasource",
    Just name' <- [textField "name" variable]
  ]
ownVariables (Resource _) spec =
  [ name'
  | Just (Array list) <- [field "variables" spec],
    variable <- Vector.toList list,
    textField "kind" variable == Just "DatasourceVariable",
    Just name' <- [field "spec" variable >>= textField "name"]
  ]

-- | What is wrong with the references of a dashboard: given its inputs, by
-- the plugin type of each, or Nothing when unbound; and the uids of the
-- data sources that it may name literally.
problems :: Format -> Value -> Map Text (Maybe Text) -> [Text] -> [Text] -> [Text]
problems format dashboard inputTypes managed known =
  titled ++ concatMap judge refs ++ unused
  where
    refs = references dashboard
    own = ownVariables format dashboard
    titled = case textField "title" dashboard of
      Just title | not (Text.null title) -> []
      _ -> ["it has no title"]
    judge (Reference Nothing (Just kind)) = ["it refers to a data source of type " <> kind <> " by its type alone: refer to an input's variable"]
    judge (Reference Nothing Nothing) = []
    judge (Reference (Just text) kind) = case variableOf text of
      Just variable
        | Just bound' <- Map.lookup variable inputTypes -> case (bound', kind) of
            (Just expected, Just actual)
              | actual /= expected && actual /= "datasource" ->
                  ["it queries the input " <> variable <> " as " <> actual <> ", but its data sources are of type " <> expected]
            _ -> []
        | variable `elem` own || variable `elem` managed -> []
        | otherwise -> ["it refers to the variable " <> variable <> ", which is neither an input nor a data source variable of the dashboard"]
      Nothing
        | text `elem` builtins || text `elem` known -> []
        | otherwise -> ["it refers to the data source " <> text <> ", which is neither an input nor one of Grafana's"]
    named = [variable | Reference (Just text) _ <- refs, Just variable <- [variableOf text]]
    unused = ["its input " <> input <> " is referred to nowhere" | input <- Map.keys inputTypes, input `notElem` named]

escape :: Text -> Text
escape = Text.concatMap (\c -> if c `elem` ("\\^$.|?*+()[]{}/" :: String) then Text.pack ['\\', c] else Text.singleton c)

-- | The variables that idr adds, which replace those of the same names.
variables :: Format -> Map Text Datasource -> Map Text Input -> Map Text Text -> [Value]
variables format datasources inputs constants =
  [datasourceVariable name' input | (name', input) <- Map.toList inputs]
    ++ [constantVariable name' value | (name', value) <- Map.toList constants]
  where
    datasourceVariable name' input =
      let offered = mapMaybe (`Map.lookup` datasources) (bound input)
          kind = case offered of
            first : _ -> type' first
            [] -> ""
          regex = "/^(" <> Text.intercalate "|" (map (escape . name) offered) <> ")$/"
          current = case offered of
            first : _ -> object ["text" .= name first, "value" .= uid first]
            [] -> object ["text" .= ("" :: Text), "value" .= ("" :: Text)]
          single = length offered <= 1
          labelled = maybe [] (\text -> ["label" .= text]) (label input)
       in case format of
            Classic ->
              object
                ( [ "type" .= ("datasource" :: Text),
                    "name" .= name',
                    "query" .= kind,
                    "regex" .= regex,
                    "current" .= current,
                    "hide" .= (if single then 2 else 0 :: Int),
                    "refresh" .= (1 :: Int),
                    "options" .= ([] :: [Value]),
                    "multi" .= False,
                    "includeAll" .= False,
                    "skipUrlSync" .= False
                  ]
                    ++ labelled
                )
            Resource _ ->
              object
                [ "kind" .= ("DatasourceVariable" :: Text),
                  "spec"
                    .= object
                      ( [ "name" .= name',
                          "pluginId" .= kind,
                          "refresh" .= ("onDashboardLoad" :: Text),
                          "regex" .= regex,
                          "current" .= current,
                          "options" .= ([] :: [Value]),
                          "multi" .= False,
                          "includeAll" .= False,
                          "hide" .= (if single then "hideVariable" else "dontHide" :: Text),
                          "skipUrlSync" .= False,
                          "allowCustomValue" .= False
                        ]
                          ++ labelled
                      )
                ]
    constantVariable name' value =
      let current = object ["text" .= value, "value" .= value]
       in case format of
            Classic ->
              object
                [ "type" .= ("constant" :: Text),
                  "name" .= name',
                  "query" .= value,
                  "current" .= current,
                  "options" .= [current],
                  "hide" .= (2 :: Int),
                  "skipUrlSync" .= True
                ]
            Resource _ ->
              object
                [ "kind" .= ("ConstantVariable" :: Text),
                  "spec"
                    .= object
                      [ "name" .= name',
                        "query" .= value,
                        "current" .= current,
                        "hide" .= ("hideVariable" :: Text),
                        "skipUrlSync" .= True
                      ]
                ]

-- | The dashboard with idr's variables in place of those of the same names,
-- first, as a variable can depend on an earlier one; without the fields
-- that Grafana takes from the object's metadata.
withVariables :: Format -> [Text] -> [Value] -> Value -> Value
withVariables Classic replaced added dashboard =
  let kept = case field "templating" dashboard >>= field "list" of
        Just (Array list) -> filter (\variable -> maybe True (`notElem` replaced) (textField "name" variable)) (Vector.toList list)
        _ -> []
      templating = setField "list" (Array (Vector.fromList (added ++ kept))) (fromMaybe (object []) (field "templating" dashboard))
      importInputs = case field "__inputs" dashboard of
        Just (Array list) -> [Array (Vector.filter (\input -> textField "type" input /= Just "datasource") list)]
        _ -> []
   in setField "templating" templating (foldr (setField "__inputs") (dropFields ["id", "uid", "version", "__inputs"] dashboard) importInputs)
withVariables (Resource _) replaced added spec =
  let kept = case field "variables" spec of
        Just (Array list) -> filter (\variable -> maybe True (`notElem` replaced) (field "spec" variable >>= textField "name")) (Vector.toList list)
        _ -> []
   in setField "variables" (Array (Vector.fromList (added ++ kept))) spec

readJson :: FilePath -> IO (Either Text Value)
readJson path = either (Left . Text.pack) Right . Aeson.eitherDecode <$> LBS.readFile path

failWith :: [Text] -> IO a
failWith messages = mapM_ (Text.hPutStrLn stderr) messages >> exitFailure

-- | Renders the dashboards of a Grafana's resources and writes the bundle
-- that the provisioner applies, with the digest of its content.
render :: FilePath -> FilePath -> IO ()
render specPath out = do
  spec <- either (failWith . pure) pure =<< readJson specPath
  datasourceList <- either (failWith . pure . Text.pack) pure (parseEither parseJSON (fromMaybe (Array mempty) (field "datasources" spec)))
  let datasources = Map.fromList [(uid d, d) | d <- datasourceList]
      known = Map.keys datasources
      newLayouts = field "newLayouts" spec /= Just (Bool False)
  declared <- either (failWith . pure . Text.pack) pure (parseEither parseJSON (fromMaybe (Array mempty) (field "dashboards" spec)))
  results <- forM declared $ \dashboard -> do
    loaded <- readJson (file dashboard)
    pure $ case loaded >>= model of
      Left problem -> Left [dashboardUid dashboard <> ": " <> problem]
      Right (Resource _, _)
        | not newLayouts -> Left [dashboardUid dashboard <> ": Grafana shows dashboards of dashboard.grafana.app/v2 only with the feature toggle dashboardNewLayouts, which its settings turn off"]
      Right (format, body) ->
        let typeOfInput input = case mapMaybe (`Map.lookup` datasources) (bound input) of
              first : _ -> Just (type' first)
              [] -> Nothing
            inputTypes = Map.map typeOfInput (inputs dashboard)
            found = problems format body inputTypes (Map.keys (constants dashboard)) known
            added = variables format datasources (inputs dashboard) (constants dashboard)
            replaced = Map.keys (inputs dashboard) ++ Map.keys (constants dashboard)
         in if null found
              then
                Right
                  ( setField "apiVersion" (String (apiVersionOf format))
                      . setField "spec" (withVariables format replaced added body)
                      $ rest dashboard
                  )
              else Left (map (\problem -> dashboardUid dashboard <> " (" <> Text.pack (file dashboard) <> "): " <> problem) found)
  let (failures, rendered) = partitionEithers results
  unless (null failures) (failWith (concat failures))
  let content = setField "version" (Number 1) (setField "dashboards" (Array (Vector.fromList rendered)) (dropFields ["datasources"] spec))
  LBS.writeFile out (canonical (setField "digest" (String (digestOf (canonical content))) content))

-- | The cheap check of the dashboards that a machine declares: their format,
-- and that they refer to their inputs and to no other data source.
check :: FilePath -> IO ()
check specPath = do
  spec <- either (failWith . pure) pure =<< readJson specPath
  let entries = case spec of
        Array list -> Vector.toList list
        _ -> []
  found <- forM entries $ \entry -> do
    let path = maybe "" Text.unpack (textField "file" entry)
        names = fromMaybe "" (textField "name" entry)
        listed key = case field key entry of
          Just (Array list) -> [text | String text <- Vector.toList list]
          _ -> []
    loaded <- readJson path
    pure $ case loaded >>= model of
      Left problem -> [names <> ": " <> problem]
      Right (format, body) ->
        map (\problem -> names <> " (" <> Text.pack path <> "): " <> problem) $
          problems format body (Map.fromList [(input, Nothing) | input <- nub (listed "inputs")]) (listed "constants") []
  unless (all null found) (failWith (concat found))
