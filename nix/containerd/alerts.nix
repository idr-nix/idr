# The default alerts on the metrics of containerd's CRI plugins.
{unit}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either;
  inherit (config.idr) telemetry;
  own = ''source=${builtins.toJSON unit},endpoint="containerd"'';
  runtime = "containerd {{ $labels.source }} on {{ $labels.machine }}";
  percentage = "{{ $value | humanizePercentage }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  total = query: "sum by (machine, source) (${query})";
  increase = metric: matchers: "increase(containerd_cri_${metric}{${own}${matchers}}[15m])";

  # Longer than the range, so that a single event does not fire, while retries
  # with a long backoff do.
  recurring = query: {
    expr = "${total query} > 0";
    for = "20m";
  };
  failing = metric: label: value:
    recurring (either label (name: ''${name}="${value}"'') (selected: increase metric ",${selected}"));

  slow = metric: let
    # Prometheus 3 stores containerd's le="5" as "5.0".
    fast = total (increase "${metric}_bucket" '',le=~"5([.]0)?"'');
    all = total (increase "${metric}_count" "");
  in {
    expr = ''
      1 - ${fast} / ${all} > 0.2
      and ${all} >= 10
    '';
    for = "15m";
  };
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting. Only scraped metrics
  # have the declaration's name as their endpoint.
  config.idr.telemetry.alerts = lib.mkIf (config.idr.containerd.cri.enable && telemetry.collecting && (telemetry.metrics.containerd.tcp or null) != null) {
    idr-containerd.rules = defaults {
      IdrContainerdImagePullsFailing =
        failing "sandboxed_image_pulls_total" "status" "failure"
        // {
          annotations.summary = "${runtime} keeps failing to pull images. Containers that need them cannot start. Check the image names, the registry's availability and the pull credentials in containerd's log.";
        };
      # The metrics library appends a second _total.
      IdrContainerdPodNetworkSetupFailing =
        failing "network_plugin_operations_errors_total_total" "operation_type" "set_up_pod"
        // {
          annotations.summary = "${runtime} keeps failing to set up Pod networks. New Pods there cannot start. Check the CNI configuration and plugins, and the network provider's agent.";
        };
      # containerd also discards events after 5 minutes without a subscriber,
      # which is normal for clients that poll. Only an operator knows whether
      # a client should stream GetContainerEvents continuously.
      IdrContainerdEventsDropped =
        recurring (increase "container_events_dropped_total" "")
        // {
          enable = false;
          annotations.summary = "${runtime} keeps dropping container events. Clients of GetContainerEvents miss changes of container state. Check that the client, such as the kubelet, stays connected and keeps up.";
        };
      IdrContainerdSandboxCreationSlow =
        slow "sandbox_runtime_create_seconds"
        // {
          annotations.summary = "${runtime} takes more than 5 seconds in the runtime for ${percentage} of the Pod sandboxes it creates. Pods start slowly. Check the machine's CPU, memory and disk load.";
        };
      IdrContainerdContainerStartSlow =
        slow "container_start_seconds"
        // {
          annotations.summary = "${runtime} takes more than 5 seconds for ${percentage} of the container starts. Check the machine's CPU, memory and disk load, and NRI plugins.";
        };
    };
  };
}
