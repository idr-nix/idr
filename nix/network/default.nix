{
  lib,
  callPackage,
  buildPackages,
  makeWrapper,
  iproute2,
  util-linux,
  nftables,
  conntrack-tools,
  procps,
  systemd,
}: let
  haskellPackages = callPackage ../haskell/package-set.nix {};
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [./app ./src ./Setup.hs ./idr-network.cabal];
          };
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [makeWrapper (lib.getBin buildPackages.haskellPackages.Agda)];
          postInstall = ''
            wrapProgram "$out/bin/idr-network" \
              --prefix PATH : ${lib.makeBinPath [iproute2 util-linux nftables conntrack-tools procps systemd]}
          '';
          platforms = lib.platforms.linux;
        });
  }
