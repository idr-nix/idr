{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    plum = callPackage ./libplum.nix {};
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./app ./cbits ./idr-portmap.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          platforms = lib.platforms.linux;
        });
  }
