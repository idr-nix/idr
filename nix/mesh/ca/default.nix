{
  lib,
  buildPackages,
  callPackage,
  makeWrapper,
  openssl,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-mesh-ca";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-mesh-ca.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    installPhase = ''
      runHook preInstall
      install -Dm755 dist/build/idr-mesh-ca/idr-mesh-ca "$out/bin/idr-mesh-ca"
      runHook postInstall
    '';
    setupHaskellDepends = [haskellPackages.idr-agda-setup];
    executableHaskellDepends = with haskellPackages; [
      aeson
      base
      bytestring
      crypton
      directory
      filepath
      idr-common
      text
      time
      unix
    ];
    executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
    postInstall = ''
      wrapProgram "$out/bin/idr-mesh-ca" --prefix PATH : ${lib.makeBinPath [openssl]}
    '';
    description = "The CA that a mesh service's instances share";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-mesh-ca";
  }
