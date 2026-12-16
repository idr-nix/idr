{-# LANGUAGE OverloadedRecordDot #-}

module Main (main) where

import Control.Concurrent.Async (race_)
import Controller qualified
import IDR.Kubernetes.Client (newClient)
import Protocol
import Rollout (rollout)
import System.Environment (getArgs)
import Transport (serve)
import Worker (worker)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["serve", path] -> do
      settings <- load @(ServerOf ()) path
      client <- newClient settings.endpoint
      let cfg = settings {kube = client}
      verdicts <- Controller.newVerdicts
      attempts <- Controller.newAttempts
      volumeClaims <- Controller.newVolumeClaims
      race_ (serve cfg (Controller.operate cfg verdicts attempts volumeClaims)) (rollout cfg)
    _ -> worker args
