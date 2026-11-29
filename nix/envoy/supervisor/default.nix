{
  lib,
  buildPackages,
  callPackage,
  makeWrapper,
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
      base
      base64-bytestring
      bytestring
      containers
      crypton
      directory
      filepath
      http-client
      http-types
      idr-common
      network
      process
      scientific
      text
      unix
    ];
    executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
    # Envoy logs through systemd-cat; the metrics are read through nsenter
    # and setpriv, of a service that systemctl finds running.
    postInstall = ''
      wrapProgram "$out/bin/idr-envoy-supervisor" --prefix PATH : ${lib.makeBinPath [systemd util-linux]}
    '';
    description = "Runs Envoy for a service, and validates its configuration";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-envoy-supervisor";
  }
