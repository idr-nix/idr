-- A daemon's pending restart under its workload's service-wide mesh turn.
-- The token is on disk before the first request to etcd: a lost reply or a
-- new controller finds the same operation again. Only the trusted roll unit
-- can write this file. It names the exact systemd invocation we may replace.
module IDR.Ceph.Node.Turn
  ( Attempt (..),
    pending,
    begin,
    acquire,
    confirm,
    markSubmitted,
    release,
    finish,
  )
where

import Control.Monad (unless)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import IDR.Ceph.Node.Settings (TurnSettings (..))
import IDR.Common.File (Durability (Durable), privateFile, removeIfExists, syncPath, write)
import IDR.Common.Process (ChildStderr (InheritStderr), readProcessBytes)
import IDR.Common.State (Held (..), encodeState, readHeld)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory)

data Attempt = Attempt {token :: Text, daemonUnit :: String, before :: Text, submitted :: Bool}

instance ToJSON Attempt where
  toJSON a = object ["operation" .= token a, "unit" .= daemonUnit a, "invocation" .= before a, "submitted" .= submitted a]

instance FromJSON Attempt where
  parseJSON = withObject "pending daemon restart" $ \o -> Attempt <$> o .: "operation" <*> o .: "unit" <*> o .: "invocation" <*> o .: "submitted"

pending :: TurnSettings -> IO (Maybe Attempt)
pending cfg = do
  let path = turnJournal cfg
  held <- readHeld 1 parseJSON path
  case held of
    Absent -> pure Nothing
    Held a -> pure (Just a)
    Unusable reason -> fail (path ++ ": " ++ reason)

begin :: TurnSettings -> String -> Text -> IO Attempt
begin cfg unit invocation = do
  uuid <- T.strip <$> TIO.readFile "/proc/sys/kernel/random/uuid"
  let attempt = Attempt ("ceph-" <> uuid) unit invocation False
  save cfg attempt
  pure attempt

-- Write before asking systemd. A lost reply leaves the same intent as a
-- queued job; inspection of that job and its invocation resolves the two.
markSubmitted :: TurnSettings -> Attempt -> IO ()
markSubmitted cfg a = unless (submitted a) (save cfg a {submitted = True})

save :: TurnSettings -> Attempt -> IO ()
save cfg attempt = do
  target <- privateFile (turnJournal cfg)
  write Durable (Just 0o600) target (encodeState 1 attempt)

request :: String -> TurnSettings -> Attempt -> IO Bool
request action cfg attempt = do
  (status, _) <- readProcessBytes InheritStderr "/etc/idr-mesh/bin/idr-mesh" ["turn", action, turnWorkload cfg, T.unpack (token attempt)]
  case status of
    ExitSuccess -> pure True
    ExitFailure 75 -> pure False
    _ -> fail ("The mesh could not " ++ action ++ " the turn for " ++ daemonUnit attempt ++ ": " ++ show status)

acquire, confirm :: TurnSettings -> Attempt -> IO Bool
acquire = request "acquire"
confirm = request "confirm"

-- Release is idempotent and conditioned on this registration and token.
-- Keep the journal if the result is uncertain, including across reboot.
release :: TurnSettings -> Attempt -> IO ()
release cfg a = do
  released <- request "release" cfg a
  unless released $ fail ("Could not release the mesh turn for " ++ daemonUnit a)

finish :: TurnSettings -> Attempt -> IO ()
finish cfg a = do
  release cfg a
  removeIfExists (turnJournal cfg)
  syncPath (takeDirectory (turnJournal cfg))
