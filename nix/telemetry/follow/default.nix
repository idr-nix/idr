{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-telemetry-follow";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./idr-telemetry-follow.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [aeson base bytestring filepath idr-common unix];
    description = "Follows a service's log file into the journal";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-telemetry-follow";
  }
