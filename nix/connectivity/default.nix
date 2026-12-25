{
  lib,
  callPackage,
  buildPackages,
  makeWrapper,
  iproute2,
  nftables,
}: let
  haskellPackages = callPackage ../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-connectivity.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
          postInstall = ''
            wrapProgram "$out/bin/idr-connectivity" \
              --prefix PATH : ${lib.makeBinPath [iproute2 nftables]}
          '';
          platforms = lib.platforms.linux;
        });
  }
