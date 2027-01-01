top: {lib, ...}: {
  imports = [(lib.modules.importApply ./worker/flake-module.nix top)] ++ top.idr-lib.importModules ./checks top;
  flake.modules.service.kubernetes-pod-mesh = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.kubernetes-pod-mesh = {
    config,
    options,
    ...
  }: let
    timeouts = top.idr-lib.concatMapServices (unit: service:
      lib.optional (service.idr ? kubernetes-pod-mesh) config.systemd.services."${unit}-switch".serviceConfig.TimeoutStartSec)
    config.system.services;
  in {
    imports = [top.self.modules.nixos.deploy];
    config = lib.mkMerge [
      {idr.deploy.minimumActivationTimeout = lib.foldl' lib.max 0 timeouts;}
      (lib.optionalAttrs (options ? idr.kubernetes-drain.switchTimeouts) {
        idr.kubernetes-drain.switchTimeouts = timeouts;
      })
    ];
  };
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-pod-mesh = {
      package = pkgs.callPackage ./controller {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-pod-mesh" ''
        cd nix/kubernetes-pod-mesh/controller
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
