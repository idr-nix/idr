{
  lib,
  buildPackages,
  callPackage,
}: let
  hp = callPackage ../../haskell/package-set.nix {};
in
  hp.mkDerivation {
    pname = "idr-valkey-proxy";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./src ./Setup.hs ./Main.hs ./Connection.hs ./idr-valkey-proxy.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [hp.idr-agda-setup];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    executableHaskellDepends = with hp; [aeson async base bytestring containers directory hedis network ram scanner stm systemd text unix];
    description = "Local connections to the primary of a Valkey service";
    license = lib.licenses.mit;
    mainProgram = "idr-valkey-proxy";
    platforms = lib.platforms.linux;
  }
