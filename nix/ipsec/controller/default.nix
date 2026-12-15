{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-ipsec-controller";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-ipsec-controller.cabal];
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
      base
      binary
      bytestring
      containers
      crypton-pem
      crypton-x509
      directory
      filepath
      filelock
      idr-common
      idr-netlink
      iproute
      network
      text
      unix
    ];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "Configures IDR IPsec sites and mesh attachments";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-ipsec-controller";
  }
