{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-ceph";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app-node ./app-apply ./src ./Setup.hs ./idr-ceph.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [aeson base64-bytestring base bytestring containers crypton directory filepath idr-common idr-netlink iproute process scientific text time unix];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Runs a machine's Ceph daemons, and applies a cluster's declared state";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  }
