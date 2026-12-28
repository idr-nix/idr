{
  lib,
  callPackage,
  libnats-c,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    libnats = libnats-c;
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./src ./idr-nats-provision.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          platforms = lib.platforms.linux;
        });
  }
