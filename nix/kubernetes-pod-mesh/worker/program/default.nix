{
  lib,
  callPackage,
  buildPackages,
}: let
  haskellPackages = callPackage ../../../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
          platforms = lib.platforms.linux;
          # CNI finds a plugin by the name of its type.
          postInstall = "ln -s idr-pod-mesh $out/bin/idr-pod-mesh-cni";
        });
  }
