{
  state,
  pkgs,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  unit = config.systemd.unitName;
  updates = config.idr.clamav-mirror.settings != null;
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  server = "ClamAV mirror {{ $labels.source }} on {{ $labels.machine }}";
  record = pkgs.writers.writeNu "clamav-mirror-metrics" (builtins.readFile ./telemetry.nu);
  metrics = "-${record} ${lib.getExe' systemdPackage "systemctl"} ${unit}-freshclam.service";
  alerts =
    {
      IdrClamavMirrorStale = {
        expr = ''time() - idr_clamav_mirror_database_timestamp_seconds{${own},database="daily"} > 7 * 86400'';
        for = "1h";
        annotations.summary = "The daily database on ${server} is over a week old.";
      };
    }
    // lib.optionalAttrs updates {
      IdrClamavMirrorUpdatesFailing = {
        expr = "up{${own}} unless on (machine, source) (time() - idr_clamav_mirror_success_timestamp_seconds{${own}} < 86400)";
        for = "6h";
        annotations.summary = "${server} has no successful update check in the last day.";
      };
      IdrClamavMirrorUpdatesSlow = {
        expr = "idr_clamav_mirror_duration_seconds{${own}} > 600 or idr_clamav_mirror_cpu_seconds{${own}} > 300";
        annotations.summary = "The latest update on ${server} took over ten minutes or five CPU minutes.";
      };
    };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = lib.mkIf config.idr.telemetry.collecting {
    systemd.services = lib.mkMerge [
      {databases.serviceConfig.ExecStartPost = [metrics];}
      (lib.mkIf updates {freshclam.serviceConfig.ExecStopPost = [metrics];})
    ];
    idr.telemetry = {
      metrics.mirror = {
        format = "prometheus";
        file = "${state}/mirror.prom";
      };
      alerts.idr-clamav-mirror.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
  };
}
