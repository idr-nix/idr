{
  setupExe,
  meshServices,
}: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.mesh;
  # Workloads need their namespace, so its unit holds no store path, which
  # an update of nixpkgs would change: that would restart every workload.
  withoutStorePaths = lib.mapAttrs (_: _: null) config.systemd.globalEnvironment;
  namespaceServices = lib.mapAttrs' (name: service:
    lib.nameValuePair "idr-mesh-netns@${name}" {
      overrideStrategy = "asDropin";
      enableDefaultPath = false;
      # A new service ID or mesh gives the workload a new namespace.
      environment = withoutStorePaths // {IDR_MESH_IDENTITY = "${service.id} ${toString service.ipv6Prefix}";};
    })
  meshServices;
in {
  config = lib.mkIf cfg.enable {
    boot.kernelModules = ["wireguard"];
    networking.firewall.allowedUDPPortRanges = [
      {
        from = cfg.portRange.from + 1;
        to = cfg.portRange.to;
      }
    ];

    assertions =
      map (unit: {
        assertion = !(lib.hasInfix builtins.storeDir config.systemd.units.${unit}.text);
        message = "${unit} must hold no store path: an update of nixpkgs would change it and restart every workload.";
      })
      (["idr-mesh-netns@.service"] ++ map (name: "idr-mesh-netns@${name}.service") (lib.attrNames meshServices));

    systemd.services =
      namespaceServices
      // {
        "idr-mesh-netns@" = {
          description = "Mesh network namespace for %i";
          # Wanted, not required: restarting the socket must not restart workloads.
          # Ordering after the socket keeps netd reachable until the namespace is
          # down. Not after netd itself: systemd would hold netd's activation
          # until this unit has stopped, while its ctl down waits for netd.
          wants = ["idr-mesh-netd.socket"];
          after = ["idr-mesh-netd.socket"];
          stopIfChanged = false;
          enableDefaultPath = false;
          environment = withoutStorePaths;
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # netd creates the keys, namespace, WireGuard link, port and declarations.
            ExecStart = "${setupExe} ctl up %i";
            ExecStopPost = "${setupExe} ctl down %i";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
          };
        };
      };
  };
}
