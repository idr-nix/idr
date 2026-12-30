{
  hardening,
  setupExe,
  meshServices,
}: {
  config,
  lib,
  ...
}: let
  services = lib.filterAttrs (_: service: service.singleton.enable) meshServices;
  rules = import ./singleton-rules.nix {inherit lib;};
  physical = config.idr.network.physical.enable;
  outer = lib.filterAttrs (_: service: service.singleton.outerPeers != []) services;
  hostTables = lib.mapAttrs' (name: service: lib.nameValuePair (rules.hostTable name) (rules.host service.singleton.outerAddresses service.singleton.outerPeers)) outer;
  marker = name: "/run/idr-mesh-apply/${name}/active";
  target = name: "idr-mesh-active@${name}";
in {
  config = lib.mkIf config.idr.mesh.enable {
    systemd.targets = lib.mapAttrs' (name: service:
      lib.nameValuePair (target name) {
        description = "Active mesh instance of ${name}";
        requires = ["idr-mesh-netns@${name}.service"];
        # A template's instances start on demand but stop with the target.
        wants = map (unit: "${unit}.service") (lib.filter (unit: !lib.hasSuffix "@" unit) service.singleton.units) ++ ["idr-mesh-fence@${name}.service"];
        unitConfig.ConditionPathExists = marker name;
      })
    services;
    systemd.services = lib.mkMerge (lib.mapAttrsToList (name: service:
      (lib.genAttrs service.singleton.units (_: {
        wantedBy = lib.mkForce [];
        partOf = ["${target name}.target"];
        unitConfig.ConditionPathExists = marker name;
      }))
      // {
        "idr-mesh-fence@${name}" = {
          description = "Stop ${name} when its mesh lease expires";
          partOf = ["${target name}.target"];
          serviceConfig = hardening.service {
            DynamicUser = false;
            PrivateNetwork = true;
            RestrictAddressFamilies = ["AF_UNIX"];
            ExecStart = "${setupExe} singleton-monitor ${name}";
            Restart = "on-failure";
            RestartSec = "1s";
          };
        };
      })
    services);
    networking.nftables.tables = lib.mkIf (!physical) (lib.mapAttrs (_: content: {
        family = "inet";
        inherit content;
      })
      hostTables);
    idr.network.physical.tables = lib.mkIf physical hostTables;
  };
}
