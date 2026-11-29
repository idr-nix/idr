{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-sip-supervisor";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-sip-supervisor.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson async base base64-bytestring bytestring containers crypton directory disk-free-space dns filepath http-client http-types idr-common idr-sip-common process scientific text time unix];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Runs a SIP gateway's Kamailio, and keeps its data current";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-sip-supervisor";
  }
