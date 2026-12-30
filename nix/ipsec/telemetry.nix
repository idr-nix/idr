{
  config,
  lib,
  ...
}: let
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  active = ''idr_mesh_workload_active{source="idr-mesh",service=${builtins.toJSON config.idr.mesh.id},workload=${builtins.toJSON unit}} == 1'';
  fresh = ''time() - node_textfile_mtime_seconds{${own},file=~"(.*/)?ipsec[.]prom"} < 120'';
  current = expr: ''(${expr}) and on (machine) (${active}) and on (machine) (${fresh})'';
  expected = "idr_ipsec_tunnel_expected{${own}} == 1";
  gateway = "IPsec gateway {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  config.idr.telemetry = lib.mkIf (config.idr.ipsec.enable && config.idr.telemetry.collecting) {
    metrics.ipsec = {
      format = "prometheus";
      file = "/run/idr-ipsec-vpn-${unit}/metrics.prom";
    };
    alerts.idr-ipsec.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrIpsecMetricsStale = {
        expr = ''${active} unless on (machine) (${fresh})'';
        for = "2m";
        annotations.summary = "Active IPsec gateway {{ $labels.workload }} on {{ $labels.machine }} has no recent tunnel observations.";
      };
      IdrIpsecTunnelDown = {
        expr = current "idr_ipsec_tunnel_up{${own}} == 0 and ${expected}";
        for = "2m";
        annotations.summary = "${gateway} has no installed tunnel.";
      };
      IdrIpsecRepeatedInitiation = {
        expr = current "increase(idr_ipsec_initiations_total{${own}}[10m]) > 5 and ${expected}";
        annotations.summary = "${gateway} repeatedly initiates its tunnel.";
      };
      IdrIpsecControllerBusy = {
        expr = current "rate(idr_ipsec_observation_seconds_total{${own}}[5m]) > 0.5 or rate(idr_ipsec_cpu_seconds_total{${own}}[5m]) > 0.2";
        for = "5m";
        annotations.summary = "The controller of ${gateway} spends over half its time reconciling the tunnel or uses more than a fifth of a CPU.";
      };
    };
  };
}
