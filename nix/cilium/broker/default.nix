{
  lib,
  buildPackages,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./app ./cbits ./src ./Setup.hs ./idr-cilium-broker.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
          platforms = lib.platforms.linux;
        });
  }
