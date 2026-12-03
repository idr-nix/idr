-- The custom setup of a package whose Haskell code calls Agda kernels. Before
-- each build and REPL, Agda compiles the given modules below src, with what
-- they import, to Haskell in the package's autogen directory, where the
-- package lists the generated MAlonzo modules. Agda compiles one module at a
-- time, with all that it imports.
module IDR.Cabal.Agda (agdaMain) where

import Distribution.Simple
import Distribution.Simple.BuildPaths (autogenPackageModulesDir)
import Distribution.Simple.LocalBuildInfo (LocalBuildInfo, buildDir, interpretSymbolicPathLBI, withPrograms)
import Distribution.Simple.Program (Program, programFindVersion, requireProgramVersion, runProgram, simpleProgram)
import Distribution.Simple.Utils (findProgramVersion, getDirectoryContentsRecursive, installOrdinaryFiles, withTempDirectory)
import Distribution.Verbosity (normal)
import System.FilePath (takeExtension, (</>))

-- Takes the path of the module to compile, relative to src.
agdaMain :: FilePath -> IO ()
agdaMain module' =
  defaultMainWithHooks
    simpleUserHooks
      { hookedPrograms = [agda],
        buildHook = \pkg info hooks flags -> generate module' info >> buildHook simpleUserHooks pkg info hooks flags,
        replHook = \pkg info hooks flags targets -> generate module' info >> replHook simpleUserHooks pkg info hooks flags targets
      }

agda :: Program
agda = (simpleProgram "agda") {programFindVersion = findProgramVersion "--numeric-version" id}

generate :: FilePath -> LocalBuildInfo -> IO ()
generate module' info = withTempDirectory normal (interpretSymbolicPathLBI info (buildDir info)) "agda" $ \source -> do
  (compiler, _, _) <- requireProgramVersion normal agda (withinVersion (mkVersion [2, 8])) (withPrograms info)
  let directory = interpretSymbolicPathLBI info (autogenPackageModulesDir info)
  -- Typecheck the sources afresh without writing .agdai beside the checked-in files.
  files <- getDirectoryContentsRecursive "src"
  installOrdinaryFiles normal source [("src", f) | f <- files, takeExtension f == ".agda"]
  runProgram
    normal
    compiler
    [ "--no-libraries",
      "--compile",
      "--ghc-dont-call-ghc",
      "--no-main",
      "-i" ++ source,
      "--compile-dir=" ++ directory,
      source </> module'
    ]
