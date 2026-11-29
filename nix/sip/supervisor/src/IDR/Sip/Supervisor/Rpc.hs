-- Kamailio's RPC, through kamcmd.
module IDR.Sip.Supervisor.Rpc
  ( Result (..),
    silent,
    succeeded,
    rpc,
    rpcAt,
    rpcUnless,
    rpcValue,
    rpcNumber,
    Entry (..),
    htableEntries,
    after,
  )
where

import Data.Char (isDigit, isSpace)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import IDR.Sip.Supervisor.Base
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)
import Text.Read (readMaybe)

-- kamcmd's answer. Its code is 0 only for a call that succeeded, and 124
-- for one that took too long.
data Result = Result {code :: Int, output :: Text, errors :: Text}

succeeded :: Result -> Bool
succeeded = (== 0) . code

-- What a call that is not made gives: as one that took too long.
silent :: Result
silent = Result 124 "" ""

-- kamcmd exits with 0 when the call fails too, and prints the error.
rpcTo :: FilePath -> [Text] -> IO Result
rpcTo socket arguments = do
  (status, out, err) <- readProcessWithExitCode "timeout" (["10", "kamcmd", "-s", "unix:" ++ socket] ++ map T.unpack arguments) ""
  let found = T.pack out
  pure $ case status of
    ExitSuccess | "error:" `T.isPrefixOf` found -> Result 1 found found
    ExitSuccess -> Result 0 found (T.pack err)
    ExitFailure failed -> Result failed found (T.pack err)

-- RPC of the current Kamailio, through a link to its socket.
rpc :: Paths -> [Text] -> IO Result
rpc at = rpcTo (runtime at </> "kamailio.ctl")

-- RPC of the Kamailio of a slot.
rpcAt :: Paths -> Slot -> [Text] -> IO Result
rpcAt at slot = rpcTo (slotDirectory at slot </> "kamailio.ctl")

-- An RPC to the current generation, unless it did not answer in time.
rpcUnless :: Bool -> Paths -> [Text] -> IO Result
rpcUnless quiet at arguments = if quiet then pure silent else rpc at arguments

-- The text after each occurrence of a marker.
after :: Text -> Text -> [Text]
after marker found = drop 1 (T.splitOn marker found)

-- The value of a field in kamcmd's output, as a number.
rpcValue :: Result -> Text -> Maybe Integer
rpcValue result name
  | not (succeeded result) = Nothing
  | otherwise = listToMaybe (mapMaybe number (bounded (output result)))
  where
    marker = name <> ": "
    -- The field's own name, not the end of another's.
    bounded found = case T.breakOn marker found of
      (_, "") -> []
      (before, rest) ->
        let value = T.drop (T.length marker) rest
         in [value | T.null before || not (word (T.last before))] ++ bounded value
    word character = isDigit character || character == '_' || (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z')
    number value = readMaybe (T.unpack (T.takeWhile (\character -> isDigit character || character == '-') value))

-- The number that kamcmd prints alone.
rpcNumber :: Result -> Maybe Integer
rpcNumber result
  | succeeded result, not (T.null value), T.all isDigit value = readMaybe (T.unpack value)
  | otherwise = Nothing
  where
    value = T.strip (output result)

data Entry = Entry {entryName :: Text, entryValue :: Text}

-- The entries of an htable, as kamcmd prints its dump.
htableEntries :: Result -> [Entry]
htableEntries result
  | not (succeeded result) = []
  | otherwise = mapMaybe entry (after "name: " (output result))
  where
    entry found = case T.breakOn "value: " found of
      (_, "") -> Nothing
      (name, rest) -> Just (Entry (T.takeWhile (not . isSpace) name) (T.takeWhile (/= '\n') (T.drop 7 rest)))
