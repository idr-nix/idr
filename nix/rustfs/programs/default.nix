{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-rustfs";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-rustfs.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson base bytestring case-insensitive clock containers crypton directory filepath http-client http-types idr-common ram scientific text time unix vector];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Places, starts and extends the members of RustFS clusters and applies their declared access";
    license = lib.licenses.mit;
    mainProgram = "idr-rustfs";
    platforms = lib.platforms.linux;
  }
