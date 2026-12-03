{
  lib,
  buildPackages,
  callPackage,
  makeWrapper,
  openssl,
  systemd,
  util-linux,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-envoy-supervisor";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./none ./src ./validate ./Setup.hs ./idr-envoy-supervisor.cabal];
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
      base64-bytestring
      bytestring
      containers
      crypton
      directory
      filepath
      grapesy
      hinotify
      http-client
      http-types
      idr-common
      idr-envoy-sds-api
      network
      process
      proto-lens
      scientific
      stm
      text
      time
      unix
    ];
    executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
    # Envoy logs through systemd-cat; the metrics are read through nsenter
    # and setpriv, of a service that systemctl finds running. The certificate
    # signer signs with openssl.
    postInstall = ''
      wrapProgram "$out/bin/idr-envoy-supervisor" --prefix PATH : ${lib.makeBinPath [systemd util-linux openssl]}
    '';
    description = "Runs Envoy for a service, and validates its configuration";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-envoy-supervisor";
  }
