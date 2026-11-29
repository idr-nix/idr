{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-sip-valkey-loaded";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./idr-sip-valkey-loaded.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [base directory hedis time];
    description = "Removes Valkey's snapshot once Valkey has loaded it";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-sip-valkey-loaded";
  }
