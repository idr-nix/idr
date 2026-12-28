_: {
  config,
  lib,
  name,
  ...
}: let
  port = config.idr.livekit-sip.settings.prometheus_port or 0;
  withMesh = config.idr.mesh.enable;
  unit = config.systemd.unitName or name;
  own = ''source=${builtins.toJSON unit},endpoint="livekit-sip"'';
  instance = "{{ $labels.source }} on {{ $labels.machine }}";
  alerts = {
    IdrLivekitSipRedisUnavailable = {
      expr = ''livekit_sip_available{${own}} == 1 and on (machine) idr_mesh_readiness_check_pass{source="idr-mesh",workload=${builtins.toJSON unit},check="livekit-sip-redis"} == 0'';
      for = "2m";
      annotations.summary = "LiveKit SIP ${instance} reports available while its Redis check fails.";
    };
    IdrLivekitSipCpuPressure = {
      expr = "livekit_node_cpu_load{${own}} > 0.8";
      for = "10m";
      annotations.summary = "LiveKit SIP ${instance} reports sustained CPU usage above 80%.";
    };
    IdrLivekitSipServerErrors = {
      expr = let
        calls = filter: "sum by (machine, source, dir) (increase(livekit_sip_calls_terminated{${own}${filter}}[10m]))";
        failed = calls '',result="server_error"'';
      in ''${failed} >= 5 and ${failed} / ${calls ""} > 0.05'';
      annotations.summary = "Server errors ended at least five calls and over 5% of calls in ten minutes on LiveKit SIP ${instance} ({{ $labels.dir }}).";
    };
    IdrLivekitSipSlowJoins = {
      # dur_join_sec includes time waiting for the remote party to answer
      # outbound calls. The join-room stage measures the bridge's work.
      expr = let
        joins = suffix: ''sum by (machine, source) (increase(livekit_sip_stage_dur_sec_${suffix}[10m]))'';
        total = joins ''count{${own},stage="join-room"}'';
        fast = joins ''bucket{${own},stage="join-room",le="2.5"}'';
      in "${total} >= 10 and ${fast} / ${total} < 0.9";
      for = "5m";
      annotations.summary = "More than 10% of room joins on LiveKit SIP ${instance} take over 2.5 seconds.";
    };
    IdrLivekitSipTerminationStuck = {
      # A direction's first stuck call creates the counter at one.
      expr = let
        stuck = "livekit_sip_calls_termination_failures{${own}}";
      in "increase(${stuck}[10m]) > 0 or (${stuck} > 0 unless ${stuck} offset 10m)";
      annotations.summary = "A call on LiveKit SIP ${instance} ({{ $labels.dir }}) took over five minutes to terminate.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config.idr.telemetry = lib.mkIf ((lib.types.ints.between 1 65535).check port) {
    metrics.livekit-sip = {
      format = "prometheus";
      tcp = {
        address = "::1";
        inherit port;
        interval = "15s";
      };
    };
    alerts.idr-livekit-sip.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    dashboards.livekit-sip = {
      file = builtins.toFile "livekit-sip-dashboard.json" (builtins.toJSON (import ./dashboard.nix {inherit lib withMesh;}));
      sourceVariable = "source";
      folder = lib.mkDefault "LiveKit";
      inputs.metrics.signal = "metrics";
      inputs.mesh = lib.mkIf withMesh {
        source = "idr-mesh";
        signal = "metrics";
        optional = true;
      };
    };
  };
}
