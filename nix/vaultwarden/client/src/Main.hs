module Main (main) where

import Data.Aeson (FromJSON, Value, eitherDecodeFileStrict', withObject, (.:))
import Data.Aeson.Types (parseEither, parseJSON)
import GHC.IO.Encoding (setFileSystemEncoding, utf8)
import IDR.Common.Process (limitDescriptors)
import IDR.Vaultwarden.Api qualified as Api
import IDR.Vaultwarden.Cli qualified as Cli
import IDR.Vaultwarden.Loop qualified as Loop
import IDR.Vaultwarden.Organization qualified as Organization
import IDR.Vaultwarden.Publication qualified as Publication
import System.Environment (getArgs)

section :: (FromJSON a) => Value -> IO a
section = either fail pure . parseEither parseJSON

main :: IO ()
main =
  getArgs >>= \case
    [command, path] -> do
      limitDescriptors
      -- User names reach a verification command through its environment.
      setFileSystemEncoding utf8
      settings <- either fail pure =<< eitherDecodeFileStrict' path
      server <- section settings
      api <- Api.connect server
      cli <- section settings
      loop <- section settings
      let targets :: (FromJSON a) => IO [a]
          targets = either fail pure (parseEither (withObject "settings" (.: "targets")) settings)
      case command of
        "organizations" -> do
          organizations <- targets
          Loop.run command loop api (map Organization.title organizations) $ \guardWrite ->
            Cli.withCli cli api $ \session ->
              mapM (\o -> Loop.isolate (Organization.title o) (Organization.pass api server.account session guardWrite o)) organizations
        "publications" -> do
          publications <- targets
          memory <- Publication.remember
          Loop.run command loop api (map Publication.title publications) $ \guardWrite ->
            Cli.withCli cli api $ \session -> Publication.pass api session memory guardWrite publications
        _ -> usage
    _ -> usage
  where
    usage = fail "usage: idr-vaultwarden organizations|publications SETTINGS"
