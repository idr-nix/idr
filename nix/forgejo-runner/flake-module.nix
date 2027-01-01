top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/webhook.nix];

  flake.modules.service.forgejo-runner = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-forgejo-runner = {
        package = pkgs.callPackage ./dispatcher {};
        update = pkgs.writers.writeNu "update-idr-forgejo-runner" ''
          cd nix/forgejo-runner/dispatcher
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
