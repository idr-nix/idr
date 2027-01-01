top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service = {
    kubernetes-drain = lib.modules.importApply ./service-module.nix top;
    kubernetes-drain-controller = lib.modules.importApply ./controller.nix top;
  };
  flake.modules.nixos.kubernetes-drain = lib.modules.importApply ./nixos-module.nix top;
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-drain = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-drain" ''
        cd nix/kubernetes-drain
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
