{
  instance,
  pkgs,
  unit,
  scan,
  scanUnit,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (config.idr) telemetry mesh;
  path = "/var/cache/${instance}/renovate.prom";
  # Renovate exits between scans. Read cgroup accounting while the unit
  # still exists, including the package managers it started.
  record = pkgs.writers.writeNu "renovate-metrics" ''
    let fields = ^${lib.getExe' systemdPackage "systemctl"} show --property=ExecMainStartTimestampMonotonic,ExecMainExitTimestampMonotonic,CPUUsageNSec,MemoryPeak ${builtins.toJSON "${scanUnit}.service"}
      | lines | parse "{name}={value}" | transpose --header-row --as-record
    let duration = (($fields.ExecMainExitTimestampMonotonic | into int) - ($fields.ExecMainStartTimestampMonotonic | into int)) / 1e6
    let failed = if $env.SERVICE_RESULT == "success" { 0 } else { 1 }
    let file = "${path}"
    let previous = try {
      open --raw $file | lines | parse "idr_renovate_runs_total {n}" | get 0.n | into int
    } catch { 0 }
    [
      $"idr_renovate_runs_total ($previous + 1)"
      $"idr_renovate_last_finish_timestamp_seconds ((date now | into int) // 1000000000)"
      $"idr_renovate_last_failed ($failed)"
      $"idr_renovate_last_duration_seconds ($duration)"
      (try { $"idr_renovate_last_cpu_seconds (($fields.CPUUsageNSec | into int) / 1e9)" })
      (try { $"idr_renovate_last_peak_memory_bytes ($fields.MemoryPeak | into int)" })
      ""
    ] | compact | str join "\n" | save --force $"($file).new"
    mv --force $"($file).new" $file
  '';
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  active = expr:
    if mesh.singleton.enable
    then ''(${expr}) unless on (machine) idr_mesh_workload_active{source="idr-mesh",workload=${builtins.toJSON unit}} == 0''
    else expr;
  job = "Renovate {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = lib.mkIf telemetry.collecting {
    systemd.services.${scan}.serviceConfig.ExecStopPost = ["-${record}"];
    idr.telemetry.metrics.renovate = {
      format = "prometheus";
      file = path;
    };
    idr.telemetry.alerts.idr-renovate.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrRenovateRunFailed = {
        expr = active "idr_renovate_last_failed{${own}} == 1";
        annotations.summary = "The latest scan by ${job} failed.";
      };
      IdrRenovateRunExpensive = {
        expr = active "idr_renovate_last_duration_seconds{${own}} > 1800 or idr_renovate_last_cpu_seconds{${own}} > 600";
        annotations.summary = "The latest scan by ${job} took over 30 minutes or ten CPU minutes.";
      };
    };
  };
}
