{
  meshExe,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.idr.mesh;
  directory = cfg.metrics.textfileDirectory;
  # The metrics files of services that have one, by service.
  files = lib.mapAttrs (_: service: {source = service.metricsFile;}) (lib.filterAttrs (_: service: service.metricsFile != null) meshServices);
  copyFiles = pkgs.writers.writeNu "idr-mesh-service-metrics" ''
    # Copies each service's metrics file into the textfile directory, and
    # removes the copies of files that are gone or no longer declared. A
    # workload owns its file, in a directory that only root creates: only a
    # regular file is copied, never what a link leads to.
    def main [directory: string, files: string] {
      let wanted = $files | from json
      for entry in ($wanted | transpose name spec) {
        let target = $directory | path join $"idr-service-($entry.name).prom"
        let copy = $"($target).new"
        rm --force $copy
        if ($entry.spec.source | path type) == "file" {
          try { ^cp --no-dereference $entry.spec.source $copy }
        }
        if ($copy | path type) == "file" {
          ^chmod 0644 $copy
          mv --force $copy $target
        } else {
          rm --force $copy $target
        }
      }
      for file in (glob ($directory | path join "idr-service-*.prom")) {
        let name = $file | path basename | str replace --regex '^idr-service-(.*)\.prom$' "$1"
        if $name not-in ($wanted | columns) {
          rm --force $file
        }
      }
    }
  '';
in {
  options.idr.mesh.metrics.textfileDirectory = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    example = "/var/lib/node-exporter-textfile";
    description = "Directory of node-exporter's textfile collector, which only root may change. The mesh writes idr-mesh.prom there every 30 seconds, and copies the metrics files of its services.";
  };

  config = lib.mkIf (cfg.enable && directory != null) {
    systemd.tmpfiles.rules = ["d ${directory} 0755 root root -"];

    systemd.services.idr-mesh-metrics = {
      description = "Mesh metrics for node-exporter";
      serviceConfig = {
        Type = "oneshot";
        # A collection that hangs must not hold off the next one.
        TimeoutStartSec = "25s";
        ExecStart = utils.escapeSystemdExecArgs [meshExe "metrics" "${directory}/idr-mesh.prom"];
        # A service's file does not fail the mesh's.
        ExecStartPost = "-${utils.escapeSystemdExecArgs [copyFiles directory (builtins.toJSON files)]}";
        # Reads the agent's and netd's state, the WireGuard links inside
        # workload namespaces, and services' metrics files.
        CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH" "CAP_SYS_ADMIN" "CAP_NET_ADMIN"];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [directory];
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
  };
}
