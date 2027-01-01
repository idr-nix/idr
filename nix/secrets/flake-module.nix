top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.secrets = lib.modules.importApply ./nixos-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-secret-history = {
        package = pkgs.callPackage ./history {};
        update = pkgs.writers.writeNu "update-idr-secret-history" ''
          cd nix/secrets/history
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
