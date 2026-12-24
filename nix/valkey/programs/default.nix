{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-valkey";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-valkey.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson base bytestring containers crypton directory filepath hedis idr-common iproute ram process scanner systemd text time unix];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Prepares, starts, reloads and stops the servers and Sentinels of Valkey services";
    license = lib.licenses.mit;
    mainProgram = "idr-valkey";
    platforms = lib.platforms.linux;
  }
