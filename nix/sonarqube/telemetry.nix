{
  top,
  url,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (config.idr) mesh telemetry;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  runtime = "sonarqube-${unit}-metrics";
  passcode = config.idr.sonarqube.settings."sonar.web.systemPasscode";
  # The collector cannot send X-Sonar-Passcode. Keep the credential in the
  # service's namespace and give the collector only the response body.
  pull = pkgs.writers.writeNu "sonarqube-metrics" ''
    let passcode = open --raw ($env.CREDENTIALS_DIRECTORY | path join passcode) | decode utf-8 | str trim --right
    cd $env.RUNTIME_DIRECTORY
    loop {
      let response = $"X-Sonar-Passcode: ($passcode)"
        | ^${lib.getExe pkgs.curl} -q --noproxy "*" --silent --fail --max-time 10 --header @- --output metrics.new $env.METRICS_URL
        | complete
      if $response.exit_code == 0 {
        mv --force metrics.new sonarqube.prom
      } else {
        rm --force sonarqube.prom
      }
      sleep 30sec
    }
  '';
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  server = "SonarQube {{ $labels.source }} on {{ $labels.machine }}";
  active = "up{${own}}" + lib.optionalString mesh.singleton.enable " unless on (machine) idr_mesh_workload_active{source=\"idr-mesh\",workload=${builtins.toJSON unit}} == 0";
  healthy =
    ''time() - node_textfile_mtime_seconds{${own},file=~"(.*/)?sonarqube[.]prom"} < 120''
    + lib.concatMapStrings (component: " and on (machine, source) sonarqube_health_${component}_status{${own}} == 1") ["web" "compute_engine" "elasticsearch"];
  alerts = {
    IdrSonarQubeUnavailable = {
      expr = "(${active}) unless on (machine, source) (${healthy})";
      for = "5m";
      annotations.summary = "${server} lacks fresh metrics or reports an unhealthy web server, Compute Engine or search index.";
    };
    IdrSonarQubeBacklog = {
      expr = "sonarqube_compute_engine_pending_tasks_total{${own}} > 10";
      for = "10m";
      annotations.summary = "${server} has over ten background tasks waiting.";
    };
    IdrSonarQubeIndexDiskPressure = {
      expr = "sonarqube_elasticsearch_disk_usage_percent{${own}} > 85 or sonarqube_elasticsearch_read_only_indices_total{${own}} > 0";
      for = "5m";
      annotations.summary = "${server} has over 85% disk usage or read-only indices.";
    };
    IdrSonarQubeDatabaseSlow = {
      expr = "sonarqube_db_latency_seconds{${own}} > 0.25";
      for = "5m";
      annotations.summary = "The database probe of ${server} takes over 250 ms.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = lib.mkIf telemetry.collecting {
    idr.secrets.sonarqube-metrics.exec = pkgs.writers.writeNu "sonarqube-passcode" "random chars --length 64 | save $env.out";
    idr.sonarqube.settings."sonar.web.systemPasscode" = lib.mkDefault config.idr.secrets.sonarqube-metrics;
    idr.secrets-restarts-units.metrics = [passcode.restartTarget];
    idr.mesh.units = lib.optional mesh.enable "metrics";
    idr.network.units = lib.optional (!mesh.enable) "metrics";
    systemd.services.metrics = {
      description = "Collect SonarQube metrics for ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      wants = [passcode.restartTarget];
      after = ["${unit}.service" passcode.restartTarget];
      partOf = ["${unit}.service"];
      environment.METRICS_URL = "${url}/api/monitoring/metrics";
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        LoadCredential = ["passcode:${passcode.path}"];
        ExecStart = pull;
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
    idr.telemetry = {
      metrics.sonarqube = {
        format = "prometheus";
        file = "/run/${runtime}/sonarqube.prom";
      };
      alerts.idr-sonarqube.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
  };
}
