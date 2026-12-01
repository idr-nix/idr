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
    pname = "idr-agentgateway-supervisor";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-agentgateway-supervisor.cabal];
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
      idr-common
      network
      process
      text
      unix
    ];
    executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
    # agentgateway logs through systemd-cat; root hands the secrets to its
    # user through setpriv.
    postInstall = ''
      wrapProgram "$out/bin/idr-agentgateway-supervisor" --prefix PATH : ${lib.makeBinPath [systemd util-linux]}
    '';
    description = "Runs agentgateway for a service";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-agentgateway-supervisor";
  }
