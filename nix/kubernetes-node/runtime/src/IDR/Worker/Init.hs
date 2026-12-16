{-# LANGUAGE OverloadedStrings #-}

-- PID 1 of the worker's PID namespace, as the worker's root. It builds the
-- parts of the worker's file system view that worker root can make itself,
-- waits for the host to attach the rest, then reaps orphans, such as
-- containerd's shims after a daemon restart, until it is told to stop.
module IDR.Worker.Init (run, reap) where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Aeson (encode)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import IDR.Worker.Linux
import IDR.Worker.Namespaces (viewsConfig)
import IDR.Worker.Settings
import IDR.Worker.Slots (subordinateBinds)
import IDR.Worker.Views (viewsRoot)
import Network.Socket qualified as Socket
import Network.Socket.ByteString qualified as SB
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesPathExist, listDirectory)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files
import System.Posix.Process (executeFile, exitImmediately, getAnyProcessStatus)
import System.Posix.Signals

scratch :: FilePath
scratch = "/run/idr-worker"

run :: Settings -> Int -> IO ()
run s channelFd = do
  channel <- Socket.mkSocket (fromIntegral channelFd)
  setup s
  SB.sendAll channel "ready\n"
  go <- SB.recv channel 64
  unless (B.strip go == "go") $ fail "the host did not complete the worker view"
  verify
  -- Mounts of the host only send events into the worker. These also pass
  -- events between its mount namespaces, never back to the host.
  forM_ (filter bindShared (binds s)) $ \b -> mountFs Nothing (bindTarget b) Nothing sharedFlag Nothing
  -- The reaper needs no mount privileges. Exec keeps PID 1 and removes
  -- the setup threads and their credentials before we report readiness.
  Socket.withFdSocket channel $ \fd -> do
    let (program, args) = restrict [] [initProgram s, "reap", show fd]
    executeFile program False args Nothing

reap :: Int -> IO ()
reap channelFd = do
  channel <- Socket.mkSocket (fromIntegral channelFd)
  SB.sendAll channel "running\n"
  published <- SB.recv channel 64
  unless (B.strip published == "published") $ fail "the host did not publish the worker"
  -- An init without a handler ignores signals from its own namespace. A
  -- handler runs in a thread of its own, where exitSuccess would end only that.
  forM_ [sigTERM, sigINT] $ \sig -> installHandler sig (Catch (exitImmediately ExitSuccess)) Nothing
  exited <- newEmptyMVar
  _ <- installHandler sigCHLD (Catch (void (tryPutMVar exited ()))) Nothing
  forever (collect >> takeMVar exited)
  where
    collect = do
      -- Fails without any child, as at first.
      status <- getAnyProcessStatus False False `catchIOError` \e -> if isDoesNotExistError e then pure Nothing else ioError e
      when (isJust status) collect

setup :: Settings -> IO ()
setup s = do
  mountFs (Just "proc") "/proc" (Just "proc") (noSuidFlag + noDevFlag + noExecFlag) Nothing
  mountFs (Just "tmpfs") scratch (Just "tmpfs") (noSuidFlag + noDevFlag) (Just "mode=0755,size=16m")
  createDirectoryIfMissing True viewsRoot
  devices' s
  mountFs (Just "tmpfs") "/tmp" (Just "tmpfs") (noSuidFlag + noDevFlag) (Just "mode=1777")
  nscd <- doesDirectoryExist "/run/nscd"
  -- The host's name service cache answers from the host's network.
  when nscd $ mountFs (Just "tmpfs") "/run/nscd" (Just "tmpfs") (readOnlyFlag + noSuidFlag + noDevFlag + noExecFlag) (Just "size=4k")
  forM_ (subordinateBinds s) $ \(source, target) ->
    mountFs (Just source) target Nothing bindFlag Nothing
  BL.writeFile (scratch </> "views.json") (encode (viewsConfig s))

-- A private /dev with the usual nodes, bound from the host's, and the
-- nodes that host units placed in the worker's device directory.
devices' :: Settings -> IO ()
devices' s = do
  let staging = scratch </> "dev"
  createDirectoryIfMissing True staging
  mountFs (Just "tmpfs") staging (Just "tmpfs") noSuidFlag (Just "mode=0755,size=64k")
  forM_ ["null", "zero", "full", "random", "urandom", "tty"] $ \n ->
    node ("/dev" </> n) (staging </> n)
  present <- doesDirectoryExist (devices s)
  when present $ copyTree (devices s) staging
  forM_ ["pts", "shm", "mqueue"] $ \d -> createDirectoryIfMissing True (staging </> d)
  mountFs (Just "devpts") (staging </> "pts") (Just "devpts") (noSuidFlag + noExecFlag) (Just "newinstance,ptmxmode=0666,mode=0620")
  mountFs (Just "shm") (staging </> "shm") (Just "tmpfs") (noSuidFlag + noDevFlag) (Just "mode=1777")
  mountFs (Just "mqueue") (staging </> "mqueue") (Just "mqueue") (noSuidFlag + noDevFlag + noExecFlag) Nothing
  forM_ [("ptmx", "pts/ptmx"), ("fd", "/proc/self/fd"), ("stdin", "/proc/self/fd/0"), ("stdout", "/proc/self/fd/1"), ("stderr", "/proc/self/fd/2")] $ \(name, target) ->
    createSymbolicLink target (staging </> name)
  mountFs (Just staging) "/dev" Nothing moveFlag Nothing
  where
    node source target = do
      writeFile target ""
      mountFs (Just source) target Nothing bindFlag Nothing
    copyTree from to = do
      names <- listDirectory from
      forM_ names $ \name -> do
        st <- getSymbolicLinkStatus (from </> name)
        if isDirectory st
          then createDirectoryIfMissing True (to </> name) >> copyTree (from </> name) (to </> name)
          else
            if isCharacterDevice st
              then do
                exists <- doesPathExist (to </> name)
                unless exists $ node (from </> name) (to </> name)
              else fail ("unexpected entry in the device directory: " ++ (from </> name))

-- The host attached /sys with the cgroup2 tree and the binds.
verify :: IO ()
verify = do
  cgroup <- doesPathExist "/sys/fs/cgroup/cgroup.controllers"
  unless cgroup $ fail "the worker view lacks /sys/fs/cgroup"
