{
  setupExe,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.idr.mesh;
  # Workloads need their namespace, so its unit holds no store path, which
  # an update of nixpkgs would change: that would restart every workload.
  withoutStorePaths = lib.mapAttrs (_: _: null) config.systemd.globalEnvironment;
  # Gives a workload the placeholder IPv4 address on a dummy interface, or
  # removes it.
  placeholder = lib.getExe (pkgs.writers.writeNuBin "idr-mesh-ipv4-placeholder" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.iproute2 pkgs.util-linux])];
    } ''
      def ip [namespace: path, ...arguments: string] {
        ^nsenter $"--net=($namespace)" ip ...$arguments
      }

      def "main add" [namespace: path] {
        if (ip $namespace link show dev idr-ipv4 | complete).exit_code != 0 {
          ip $namespace link add idr-ipv4 type dummy
        }
        ip $namespace address replace 192.0.0.8/32 dev idr-ipv4
        ip $namespace link set idr-ipv4 up
      }

      def "main remove" [namespace: path] {
        if ($namespace | path exists) {
          ip $namespace link delete dev idr-ipv4 | complete | ignore
        }
      }

      def main [] {}
    '');
  # Workloads with the placeholder address, which a unit of their own adds
  # before any of their units start, apart from their environments.
  placeholders = lib.filterAttrs (_: service: service.ipv4Placeholder) meshServices;
  units = name: meshServices.${name}.networkUnits;
  steps = name: ["idr-mesh-apply@${name}.service" "idr-mesh-firewall@${name}.service"];
  namespaceServices = lib.mapAttrs' (name: service:
    lib.nameValuePair "idr-mesh-netns@${name}" {
      overrideStrategy = "asDropin";
      enable = config.systemd.services.${name}.enable;
      wantedBy = lib.optional config.systemd.services.${name}.enable "multi-user.target";
      wants =
        if service.singleton.enable
        then ["idr-mesh-candidate@${name}.target"]
        else steps name;
      enableDefaultPath = false;
      serviceConfig = lib.mkMerge [
        (lib.mkIf (service.nameFile != null) {
          RuntimeDirectory = "idr-mesh-names/${name}";
          ExecStartPre = utils.escapeSystemdExecArgs [setupExe "instance-name" name service.nameFile];
        })
        # A workload's own restarts start a failed namespace again. A standby
        # runs no workload until it has one.
        (lib.mkIf service.singleton.enable {
          Restart = "on-failure";
          RestartSec = "5s";
        })
      ];
      # Starts by hand or for a unit that needs the namespace count towards
      # the limit too. At the default they would end its restarts for good.
      unitConfig = lib.mkIf service.singleton.enable {StartLimitIntervalSec = 0;};
      # Recreate the transport when the service changes identity or mesh.
      environment = withoutStorePaths // {IDR_MESH_IDENTITY = "${service.id} ${toString service.ipv6Prefix}${lib.optionalString service.singleton.enable " singleton"}";};
    })
  meshServices;
in {
  config = lib.mkIf cfg.enable {
    idr.systemd.requiredPaths = lib.mapAttrs' (name: service:
      lib.nameValuePair "idr-mesh-netns@${name}" (
        [service.nameFile]
        ++ lib.optional (service.dataDir != null && service.stateDirectory != null && lib.hasPrefix (service.dataDir + "/") service.nameFile) service.stateDirectory
      ))
    (lib.filterAttrs (_: service: service.nameFile != null) meshServices);
    systemd.tmpfiles.rules = ["d /var/lib/idr-mesh-names 0700 root root -"];
    # When a drop-in disappears, systemd can start the bare template
    # while the switch still retains the old namespace for drainage.
    environment.etc."idr-mesh/enabled".source =
      pkgs.linkFarm "idr-mesh-enabled"
      (lib.mapAttrs (_: service: service.settingsFile) (lib.filterAttrs (name: _: config.systemd.services.${name}.enable) meshServices));
    boot.kernelModules = ["wireguard"];
    networking.firewall.allowedUDPPortRanges = lib.mkIf (!config.idr.network.physical.enable) [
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

    # While a failed unit waits for its restart, systemd already starts the
    # units that it wants, except those it is ordered after. The steps require
    # the namespace, so it would start again at once instead. A candidate's
    # namespace therefore wants them through a target that is ordered before it,
    # and before them, as a target otherwise comes after what it wants.
    systemd.targets = lib.mapAttrs' (name: _:
      lib.nameValuePair "idr-mesh-candidate@${name}" {
        description = "Mesh secrets and firewall of the candidate ${name}";
        wants = steps name;
        before = ["idr-mesh-netns@${name}.service"] ++ steps name;
        # The target stays active between the attempts, and systemd drops the
        # start of an active unit with all that it pulls in, but not a restart.
        partOf = ["idr-mesh-netns@${name}.service"];
        unitConfig.StopWhenUnneeded = true;
      }) (lib.filterAttrs (_: service: service.singleton.enable) meshServices);

    systemd.services =
      namespaceServices
      // lib.concatMapAttrs (name: _: let
        namespace = "/run/idr-mesh-netns/${name}/namespace";
        netns = "idr-mesh-netns@${name}.service";
        # The file tells the workload's start that the address is there; see
        # shared.nix.
        step = "/run/idr-mesh-steps/${name}/ipv4";
      in
        {
          "idr-mesh-ipv4-${name}" = {
            description = "Mesh IPv4 placeholder for ${name}";
            bindsTo = [netns];
            after = [netns];
            partOf = [netns];
            before = map (unit: "${unit}.service") (lib.filter (unit: !lib.hasSuffix "@" unit) (units name));
            # Leave the placeholder in place across package updates.
            unitConfig = {
              StopWhenUnneeded = true;
              StartLimitIntervalSec = 0;
            };
            restartIfChanged = false;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStartPre = "${pkgs.coreutils}/bin/rm --force ${step}";
              ExecStart = "${placeholder} add ${namespace}";
              ExecStartPost = "${pkgs.coreutils}/bin/install -D --mode=0644 /dev/null ${step}";
              ExecStop = "${placeholder} remove ${namespace}";
              ExecStopPost = "${pkgs.coreutils}/bin/rm --force ${step}";
              Restart = "on-failure";
              RestartSec = "5s";
              CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN"];
              NoNewPrivileges = true;
            };
          };
        }
        // lib.genAttrs (units name) (_: {
          # Wanted, as its other steps; see service-module.nix.
          wants = ["idr-mesh-ipv4-${name}.service"];
          after = ["idr-mesh-ipv4-${name}.service"];
        }))
      placeholders
      // {
        "idr-mesh-netns@" = {
          description = "Mesh network namespace for %i";
          # Wanted, not required: restarting the socket must not restart workloads.
          # Ordering after the socket keeps netd reachable until the namespace is
          # down. Not after netd itself: systemd would hold netd's activation
          # until this unit has stopped, while its ctl down waits for netd.
          wants = ["idr-mesh-netd.socket" config.idr.network.prepareUnit];
          after = ["idr-mesh-netd.socket" config.idr.network.prepareUnit];
          stopIfChanged = false;
          enableDefaultPath = false;
          environment = withoutStorePaths;
          unitConfig.ConditionPathExists = "/etc/idr-mesh/enabled/%i";
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # netd owns the WireGuard transport inside the prepared namespace.
            ExecStart = "${setupExe} ctl up %i";
            ExecStopPost = "${setupExe} ctl down %i";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
          };
        };
      };
  };
}
