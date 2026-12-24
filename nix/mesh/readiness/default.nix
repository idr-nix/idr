{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-mesh-readiness";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./cbits ./idr-mesh-readiness.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [aeson async base bytestring containers directory filepath idr-common process stm systemd text unix];
    description = "Runs the mesh readiness checks in the application's service environment";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-mesh-readiness";
  }
