{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-sip-records";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./idr-sip-records.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [aeson base bytestring directory filepath idr-common process time unix];
    description = "A SIP gateway's records of calls";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-sip-records";
  }
