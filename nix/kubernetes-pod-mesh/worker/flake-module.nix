top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  # These join the modules of the same names from kubernetes-node, so that a
  # worker has the option wherever it is declared.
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
      idr.packages.idr-pod-mesh = {
        package = pkgs.callPackage ./program {};
        update = pkgs.writers.writeNu "update-idr-pod-mesh" ''
          cd nix/kubernetes-pod-mesh/worker/program
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
