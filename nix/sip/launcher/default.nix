{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-sip-rtpengine";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-sip-rtpengine.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson base bytestring directory filepath idr-common idr-sip-common network process text time unix];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Runs a SIP gateway's rtpengine, and hands its calls over to a new one";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-sip-rtpengine";
  }
