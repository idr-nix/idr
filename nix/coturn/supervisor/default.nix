{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-coturn";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-coturn.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson base base64-bytestring bytestring containers crypton directory filepath http-client http-types idr-common idr-sip-common network process text time unix];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Runs a coturn gateway in generations that drain";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-coturn";
  }
