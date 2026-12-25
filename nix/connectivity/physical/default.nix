{
  lib,
  callPackage,
  haskell,
  iproute2,
  makeWrapper,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskell.lib.overrideCabal (haskell.lib.justStaticExecutables haskellPackages.idr-underlay) (old: {
    executableToolDepends = (old.executableToolDepends or []) ++ [makeWrapper];
    postInstall = ''
      wrapProgram "$out/bin/idr-underlay" --prefix PATH : ${lib.makeBinPath [iproute2]}
    '';
  })
