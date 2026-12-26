{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-livekit-sip-resources";
    version = "0.1.0.0";
    src = ./.;
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [
      aeson
      base
      bytestring
      containers
      filepath
      http-client
      http-client-tls
      http-types
      idr-common
      idr-livekit-common
      text
      time
    ];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Declarative management of LiveKit SIP trunks and dispatch rules";
    license = lib.licenses.mit;
    mainProgram = "idr-livekit-sip-resources";
    platforms = lib.platforms.linux;
  }
