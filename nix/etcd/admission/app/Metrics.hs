module Metrics (Metric (..), publish) where

import Data.ByteString.Char8 qualified as B
import Data.List (intercalate)
import IDR.Common.File qualified as File

data Metric = Metric String [(String, String)] Double

publish :: FilePath -> [Metric] -> IO ()
publish path metrics = do
  file <- File.privateFile path
  File.write File.Atomic (Just 0o600) file (B.pack (unlines (map render metrics)))
  where
    render (Metric name labels value) = name ++ "{" ++ intercalate "," [key ++ "=" ++ show label | (key, label) <- labels] ++ "} " ++ show value
