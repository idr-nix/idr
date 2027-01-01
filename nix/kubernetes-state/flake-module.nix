top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.kubernetes-state = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.kubernetes-state = {
    config,
    options,
    ...
  }: let
    publishers = top.idr-lib.concatMapServices (unit: service: let
      retry = config.systemd.services."${unit}-retry";
    in
      lib.optional (service.idr ? kubernetes-state) {
        name = "${unit}.service";
        held = service.idr.kubernetes-state.wait && config.systemd.services.${unit}.enable;
        # The switch includes the publisher. Its announcement runs afterwards.
        waits = ["${unit}-switch.service"] ++ lib.optional retry.enable "${unit}-retry.service";
        timeout =
          config.systemd.services."${unit}-switch".serviceConfig.TimeoutStartSec
          + (
            if retry.enable
            then retry.serviceConfig.TimeoutStartSec
            else 0
          );
      })
    config.system.services;
    groups = lib.partition (p: p.held) publishers;
  in {
    imports = [top.self.modules.nixos.deploy];
    config = lib.mkMerge [
      {
        idr.deploy.minimumActivationTimeout = lib.foldl' lib.max 0 (map (p: p.timeout + 60) publishers);
      }
      (lib.optionalAttrs (options ? idr.kubernetes-drain.postRecoveryUnits) {
        idr.kubernetes-drain.switchTimeouts = map (p: p.timeout) groups.wrong;
        idr.kubernetes-drain.postRecoveryUnits = map (p: p.name) groups.right;
        # Still queue background repair before announcing after a drain.
        idr.kubernetes-drain.postRecoveryWaits = lib.concatMap (p: p.waits) groups.right;
      })
      (lib.optionalAttrs (options.environment ? persistence) {
        environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
          ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = top.idr-lib.concatMapServices (unit: service:
            lib.optional (service.idr ? kubernetes-state && !(service.idr.dataDirs ? default)) {
              directory = service.idr.stateDirectories.default;
              mode = "0700";
            })
          config.system.services;
        };
      })
    ];
  };
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-state = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-state" ''
        cd nix/kubernetes-state
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
