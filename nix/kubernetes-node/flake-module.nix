top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules = {
    service.kubernetes-node = lib.modules.importApply ./service-module.nix top;
    nixos.kubernetes-node = lib.modules.importApply ./nixos-module.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-kubernetes-worker = {
        package = pkgs.callPackage ./runtime {};
        update = pkgs.writers.writeNu "update-idr-kubernetes-worker" ''
          cd nix/kubernetes-node/runtime
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
