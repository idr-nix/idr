{
  lib,
  callPackage,
  buildPackages,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-kubernetes-pod-mesh.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
          platforms = lib.platforms.linux;
        });
  }
