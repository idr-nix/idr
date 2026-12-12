{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-mesh-declaration";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-mesh-declaration.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    installPhase = ''
      runHook preInstall
      install -Dm755 dist/build/idr-mesh-declaration/idr-mesh-declaration "$out/bin/idr-mesh-declaration"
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
      ram
      text
      time
      unix
    ];
    executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
    description = "The declaration that a mesh service's instances follow: the newest";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-mesh-declaration";
  }
