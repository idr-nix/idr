import Control.Concurrent
import System.Environment (getEnv)
import System.Posix.Signals

main :: IO ()
main = do
  version <- getEnv "REVISION"
  stop <- newEmptyMVar
  hangup <- newEmptyMVar
  _ <- installHandler sigTERM (Catch (putMVar stop ())) Nothing
  -- The test hangs up an ongoing call. Only process exit tells IDR that
  -- the drain has finished.
  _ <- installHandler sigUSR1 (Catch (putMVar hangup ())) Nothing
  takeMVar stop
  if version == "long" then takeMVar hangup else threadDelay 1000000
