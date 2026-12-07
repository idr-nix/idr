top: {lib, ...}: {
  flake.modules.nixos.oidc-tokens = lib.modules.importApply ./nixos-module.nix top;

  perSystem = {pkgs, ...}: {
    packages.idr-oidc-login = pkgs.callPackage ./login {};
  };
}
