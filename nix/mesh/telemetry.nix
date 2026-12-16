# The mesh's telemetry: its state as metrics while the machine collects, with
# alerts on them, the telemetry source of each of its units, and the
# workloads' namespaces.
{
  meshExe,
  meshServices,
}: {
  config,
  lib,
  options,
  utils,
  ...
}: let
  cfg = config.idr.mesh;
  directory = "/run/idr-mesh-metrics";
  namespace = name: "/run/idr-mesh-netns/${name}/namespace";
  # The units that the mesh runs for each workload, whose journal is the
  # workload's: instances of these templates, named after the workload, ...
  workloadTemplates = [
    "idr-mesh-active@.target"
    "idr-mesh-apply@.service"
    "idr-mesh-candidate@.target"
    "idr-mesh-declare@.path"
    "idr-mesh-declare@.service"
    "idr-mesh-declare-again@.service"
    "idr-mesh-declared@.service"
    "idr-mesh-drain@.service"
    "idr-mesh-fence@.service"
    "idr-mesh-firewall@.service"
    "idr-mesh-netns@.service"
    "idr-mesh-prepare@.service"
    "idr-mesh-reload@.service"
    "idr-mesh-roll-failed@.service"
    "idr-mesh-roll-finish@.service"
    "idr-mesh-settled@.service"
    "idr-mesh-tls@.path"
    "idr-mesh-tls@.service"
    "idr-mesh-tls@.timer"
    "idr-mesh-tls-apply@.service"
    "idr-mesh-tls-configured@.service"
    "idr-mesh-tls-renewed@.service"
  ];
  # ... and units of these names followed by a dash and the workload's.
  workloadPrefixes = ["idr-mesh-ipv4"];
  workloadUnits = name:
    map (builtins.replaceStrings ["@."] ["@${name}."]) workloadTemplates
    ++ map (prefix: "${prefix}-${name}.service") workloadPrefixes;
in {
  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.mkIf (config.idr.telemetry.collecting or false) {
      systemd.services.idr-mesh-metrics = {
        description = "Mesh metrics for the telemetry collector";
        serviceConfig = {
          Type = "oneshot";
          # A collection that hangs must not hold off the next one.
          TimeoutStartSec = "25s";
          ExecStart = utils.escapeSystemdExecArgs [meshExe "metrics" "${directory}/mesh.prom"];
          # Reads the agent's and netd's state, and the WireGuard links inside
          # workload namespaces.
          CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH" "CAP_SYS_ADMIN" "CAP_NET_ADMIN"];
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          RuntimeDirectory = "idr-mesh-metrics";
          # The file stays between two runs, where root copies it from.
          RuntimeDirectoryPreserve = true;
        };
      };

      systemd.timers.idr-mesh-metrics = {
        description = "Write mesh metrics every 30 seconds";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnActiveSec = "1s";
          OnUnitActiveSec = "30s";
          AccuracySec = "1s";
        };
      };
    })

    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry = {
        # The mesh's own units, which work for every workload; health.nix and
        # link.nix add theirs.
        sources.idr-mesh = {
          units = [
            "idr-mesh-attachments.service"
            "idr-mesh-attachments-owner.service"
            "idr-mesh-agent.service"
            "idr-mesh-clear.service"
            "idr-mesh-firewall-refresh.service"
            "idr-mesh-metrics.service"
            "idr-mesh-metrics.timer"
            "idr-mesh-netd.service"
            "idr-mesh-netd.socket"
            "idr-mesh-shared-refresh.service"
            "idr-mesh-trust-configured.service"
            "idr-mesh-turn.socket"
            # An instance for each request, from any workload.
            "idr-mesh-turn@.service"
            "idr-mesh-roll-retry.service"
            "idr-mesh-roll-retry.timer"
            "idr-mesh-verify.service"
          ];
          metrics.mesh = {
            format = "prometheus";
            file = "${directory}/mesh.prom";
          };
          alerts.idr-mesh.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix);
          # One dashboard for the fleet: every machine declares it alike.
          dashboards.workloads = {
            file = ./dashboards/workloads.json;
            folder = lib.mkDefault "Mesh";
            inputs = {
              metrics.signal = "metrics";
              logs = {
                signal = "logs";
                optional = true;
              };
            };
          };
        };
        helperUnits = lib.mapAttrs (name: _: workloadUnits name) meshServices;
        namespaces = lib.mapAttrs' (name: service:
          lib.nameValuePair (namespace name) {
            unit = "idr-mesh-netns@${name}.service";
            private = service.joined == {};
          })
        meshServices;
        unitNamespaces = lib.concatMapAttrs (name: service:
          lib.genAttrs (map (unit: "${unit}.service") service.networkUnits) (_: namespace name))
        meshServices;
      };

      assertions = let
        # The units named idr-mesh-*, an instance by its template.
        defined = lib.unique (lib.concatMap (kind:
          map (name: let
            template = builtins.match "(idr-mesh-[^@]*@).*" name;
            unit =
              if template == null
              then name
              else lib.head template;
          in "${unit}.${lib.removeSuffix "s" kind}")
          (lib.filter (lib.hasPrefix "idr-mesh-") (lib.attrNames config.systemd.${kind})))
        ["services" "sockets" "timers" "paths" "targets"]);
        claimed = lib.genAttrs (config.idr.telemetry.sources.idr-mesh.units ++ workloadTemplates ++ lib.concatMap workloadUnits (lib.attrNames meshServices)) (_: null);
        unclaimed = lib.filter (unit: !(claimed ? ${unit})) defined;
      in [
        {
          assertion = unclaimed == [];
          message = "Each unit named idr-mesh-* belongs to a workload's telemetry source or to the source idr-mesh, as nix/mesh/telemetry.nix lists them; these belong to neither: ${lib.concatStringsSep ", " unclaimed}.";
        }
      ];
    })
  ]);
}
