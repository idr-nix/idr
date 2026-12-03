{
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
        wants = map (unit: "${unit}.service") service.singleton.units ++ ["idr-mesh-fence@${name}.service"];
        unitConfig.ConditionPathExists = marker name;
      })
    services;
    systemd.services = lib.mkMerge (lib.mapAttrsToList (name: service: let
      boot = lib.optional config.systemd.services.${name}.enable "multi-user.target";
    in
      (lib.genAttrs service.singleton.units (_: {
        wantedBy = lib.mkForce [];
        partOf = ["${target name}.target"];
        unitConfig.ConditionPathExists = marker name;
      }))
      // {
        # A standby needs its namespace and firewall in order to campaign.
        "idr-mesh-netns@${name}".wantedBy = boot;
        "idr-mesh-firewall@${name}" = {
          overrideStrategy = "asDropin";
          wantedBy = ["idr-mesh-netns@${name}.service"];
        };
        "idr-mesh-fence@${name}" = {
          description = "Stop ${name} when its mesh lease expires";
          partOf = ["${target name}.target"];
          serviceConfig = {
            ExecStart = "${setupExe} singleton-monitor ${name}";
            Restart = "on-failure";
            RestartSec = "1s";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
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
