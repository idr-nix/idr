_: {
  config,
  lib,
  name,
  ...
}: let
  meshEnabled = config.idr.mesh.enable;
  port = config.idr.livekit-egress.settings.prometheus_port or 0;
  scrape = (lib.types.ints.between 1 65535).check port;
  unit = config.systemd.unitName or name;
  source = "source=${builtins.toJSON unit}";
  worker = ''${source},endpoint="livekit-egress"'';
  instance = "{{ $labels.source }} on {{ $labels.machine }}";

  # Egress creates each series on its first event. Include that first
  # observation even if the counter never increases again.
  recent = metric: "increase(${metric}[10m]) > 0 or (${metric} > 0 unless ${metric} offset 10m)";
  slow = metric: selector: let
    samples = suffix: "sum by (machine, source) (increase(${metric}_${suffix}[10m]))";
    total = samples "count{${worker},${selector}}";
    fast = samples ''bucket{${worker},${selector},le=~"5000([.]0)?"}'';
  in "${total} >= 10 and ${fast} / ${total} < 0.9";
  # A handler creates the matching end counter only on recovery.
  stalled = kind: let
    starts = "livekit_egress_${kind}_stalls_total{${worker}}";
    ends = "livekit_egress_${kind}_stall_ends_total{${worker}}";
  in "(${starts} - ${ends} or ${starts}) > 0";
  alerts = {
    IdrLivekitEgressScrapeFailed = {
      expr = "up{${worker}} == 0";
      for = "5m";
      annotations.summary = "The collector cannot reach LiveKit Egress metrics for ${instance}.";
    };
    IdrLivekitEgressHandlerFailed = {
      expr = recent ''livekit_egress_handler_results_total{${worker},result!="completed"}'';
      annotations.summary = "A {{ $labels.type }} handler on LiveKit Egress ${instance} ended with {{ $labels.result }}.";
    };
    IdrLivekitEgressUpdateFailed = {
      expr = recent ''livekit_egress_io_update_failures_total{${worker},outcome=~"failed|abandoned|unowned"}'';
      annotations.summary = "LiveKit Egress ${instance} lost job status updates ({{ $labels.outcome }}).";
    };
    IdrLivekitEgressSlowStarts = {
      expr = slow "livekit_psrpc_request_time_ms" ''method="StartEgress"'';
      for = "5m";
      annotations.summary = "Over 10% of successful StartEgress requests on ${instance} take longer than five seconds.";
    };
    IdrLivekitEgressUploadFailed = {
      expr = recent ''livekit_egress_pipeline_uploads{${worker},status!="success"}'';
      annotations.summary = "LiveKit Egress ${instance} failed a primary {{ $labels.type }} upload ({{ $labels.status }}).";
    };
    IdrLivekitEgressBackupUsed = {
      expr = recent "livekit_egress_backup_storage_writes{${worker}}";
      annotations.summary = "LiveKit Egress ${instance} wrote {{ $labels.output_type }} output to backup storage.";
    };
    IdrLivekitEgressSlowUploads = {
      # The upstream metric spells pipeline as pipline.
      expr = slow "livekit_egress_pipline_upload_response_time_ms" ''status="success"'';
      for = "5m";
      annotations.summary = "Over 10% of successful uploads from LiveKit Egress ${instance} take longer than five seconds.";
    };
    IdrLivekitEgressOutputStalled = {
      expr = ''${stalled "production"} or ${stalled "delivery"}'';
      for = "2m";
      annotations.summary = "LiveKit Egress ${instance} has stalled {{ $labels.output_kind }} output for {{ $labels.type }}.";
    };
    IdrLivekitEgressOverloaded = {
      expr = "livekit_load_ratio{${worker}} >= 1";
      for = "10m";
      annotations.summary = "LiveKit Egress ${instance} has reached its configured {{ $labels.type }} capacity.";
    };
    IdrLivekitEgressDrainDelayed = {
      expr = "livekit_egress_is_disabled{${worker}} == 1";
      for = "3h";
      annotations.summary = "LiveKit Egress ${instance} has been draining for three hours.";
    };
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config.idr.telemetry = lib.mkIf scrape {
    # A handler can exit successfully after reporting a failed recording.
    alerts.idr-livekit-egress-logs = {
      language = "logql";
      rules.IdrLivekitEgressRecordingFailed = {
        expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${source}} |= "egress_failed" |= "egressID" [10m])) > 0'';
        annotations.summary = lib.mkDefault "LiveKit Egress ${instance} reported a failed recording or stream.";
      };
      rules.IdrLivekitEgressStorageFull = {
        expr = lib.mkDefault ''sum by (machine, source) (count_over_time({${source}} |~ "(?i)(no space left|disk quota exceeded)" [10m])) > 0'';
        annotations.summary = lib.mkDefault "LiveKit Egress ${instance} ran out of storage space.";
      };
    };
    metrics.livekit-egress = {
      format = "prometheus";
      tcp = {
        address = "::1";
        inherit port;
        interval = "15s";
      };
    };
    alerts.idr-livekit-egress.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    dashboards.livekit-egress = {
      file = builtins.toFile "livekit-egress-dashboard.json" (builtins.toJSON (import ./dashboard.nix {inherit lib meshEnabled;}));
      sourceVariable = "source";
      folder = lib.mkDefault "LiveKit";
      inputs.metrics.signal = "metrics";
      inputs.mesh = lib.mkIf meshEnabled {
        source = "idr-mesh";
        signal = "metrics";
        optional = true;
      };
    };
  };
}
