top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.kubernetes-bootstrap = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.kubernetes-bootstrap = {
    config,
    options,
    ...
  }: let
    bootstraps = top.idr-lib.concatMapServices (unit: service: let
      isolation = config.systemd.services."${unit}-isolation";
    in
      lib.optional (service.idr ? kubernetes-bootstrap) {
        switch = config.systemd.services."${unit}-switch".serviceConfig.TimeoutStartSec;
        wait = lib.optional isolation.enable "${unit}-isolation.service";
        timeout =
          if isolation.enable
          then isolation.serviceConfig.TimeoutStartSec
          else 0;
      })
    config.system.services;
  in {
    imports = [top.self.modules.nixos.deploy];
    config = lib.mkMerge [
      {
        idr.deploy.minimumActivationTimeout = lib.foldl' lib.max 0 (map (b: b.switch + b.timeout + 60) bootstraps);
      }
      (lib.optionalAttrs (options ? idr.kubernetes-drain.postRecoveryWaits) {
        idr.kubernetes-drain.switchTimeouts = map (b: b.switch) bootstraps;
        idr.kubernetes-drain.postRecoveryWaits = lib.concatMap (b: b.wait) bootstraps;
      })
    ];
  };
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-manifests = {
      package = pkgs.callPackage ./manifests {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-manifests" ''
        ^nix flake update nixpkgs
      '';
    };
    idr.packages.idr-kubernetes-bootstrap = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-bootstrap" ''
        cd nix/kubernetes-bootstrap
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
