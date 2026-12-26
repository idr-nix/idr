{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-livekit-keys";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-livekit-keys.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [
      aeson
      async
      base
      bytestring
      containers
      crypton
      directory
      filepath
      hinotify
      http-client
      http-types
      idr-common
      idr-livekit-common
      process
      text
      time
      unix
    ];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Activation of LiveKit signing credentials across mesh replicas";
    license = lib.licenses.mit;
    mainProgram = "idr-livekit-keys";
    platforms = lib.platforms.linux;
  }
