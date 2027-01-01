# Tests of the alerts on containerd's CRI metrics, as a module of its service.
# promtool runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) relabelled;
  sample = metric: promql.sample "containerd_cri_${metric}";
  unit = config.systemd.unitName;
  scenario = promql.scenario {
    source = unit;
    endpoint = "containerd";
    # A label of the operator's, which the alerts do not have.
    environment = "test";
  };
  firing = summary: machine: {
    exp_labels = {
      source = unit;
      inherit machine;
    };
    exp_annotations.summary = "containerd ${unit} on ${machine} ${summary}";
  };

  # Every ten minutes until 50m. The first event creates the series, which is
  # no increase yet.
  repeated = "_x10 1x9 2x9 3x9 4x9 5x20";
  # A burst at 10m and a single event at 30m, further apart than the range.
  occasional = "0x9 5x19 6x40";

  recurring = {
    alert,
    metric,
    # Labels of the events that the alert counts, and of others.
    counted ? {},
    ignored ? null,
    summary,
  }: let
    events = machine: labels: sample metric (labels // {inherit machine;});
  in
    scenario {
      inherit alert;
      input =
        [
          (events "plain" counted repeated)
          (events "occasional" counted occasional)
        ]
        ++ lib.optionals (ignored != null) [
          (events "relabelled" (relabelled counted) repeated)
          (events "ignored" ignored repeated)
          # The operator's label has the value that the alert looks for.
          (events "misleading" (relabelled ignored // counted) repeated)
        ];
      at = let
        fires = map (firing summary) (["plain"] ++ lib.optional (ignored != null) "relabelled");
      in {
        "39m" = [];
        "40m" = fires;
        "62m" = fires;
        "66m" = [];
      };
    };

  slow = {
    alert,
    metric,
    summary,
  }: let
    # Operations within five seconds, and all.
    durations = machine: le: labels: fast: all: [
      (sample "${metric}_bucket" (labels // {inherit machine le;}) fast)
      (sample "${metric}_count" (labels // {inherit machine;}) all)
    ];
    runc = {runtime = "io.containerd.runc.v2";};
    kata = {runtime = "io.containerd.kata.v2";};
    # Two runtimes, which reach ten operations only together. One is slow until
    # 40m.
    affected = machine: le: label:
      durations machine le (label runc) "0x40 0+0.4x29" "0+0.4x70"
      ++ durations machine le (label kata) "0+0.4x70" "0+0.4x70"
      ++ [
        (sample "${metric}_bucket" (label runc
          // {
            inherit machine;
            le = "10.0";
          }) "0+0.4x70")
      ];
  in
    scenario {
      inherit alert;
      input =
        affected "plain" "5" lib.id
        ++ affected "relabelled" "5.0" relabelled
        # Nine operations in 15 minutes, all slow, and many of which 15% are.
        ++ durations "quiet" "5.0" runc "0x70" "0+0.6x70"
        ++ durations "healthy" "5.0" runc "0+17x70" "0+20x70";
      at = {
        "25m" = [];
        "35m" = map (firing summary) ["plain" "relabelled"];
        "60m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-containerd.tests = [
    (recurring {
      alert = "IdrContainerdImagePullsFailing";
      metric = "sandboxed_image_pulls_total";
      counted.status = "failure";
      ignored.status = "success";
      summary = "keeps failing to pull images. Containers that need them cannot start. Check the image names, the registry's availability and the pull credentials in containerd's log.";
    })
    (recurring {
      alert = "IdrContainerdPodNetworkSetupFailing";
      metric = "network_plugin_operations_errors_total_total";
      counted.operation_type = "set_up_pod";
      ignored.operation_type = "tear_down_pod";
      summary = "keeps failing to set up Pod networks. New Pods there cannot start. Check the CNI configuration and plugins, and the network provider's agent.";
    })
    (recurring {
      alert = "IdrContainerdEventsDropped";
      metric = "container_events_dropped_total";
      summary = "keeps dropping container events. Clients of GetContainerEvents miss changes of container state. Check that the client, such as the kubelet, stays connected and keeps up.";
    })
    (slow {
      alert = "IdrContainerdSandboxCreationSlow";
      metric = "sandbox_runtime_create_seconds";
      summary = "takes more than 5 seconds in the runtime for 50% of the Pod sandboxes it creates. Pods start slowly. Check the machine's CPU, memory and disk load.";
    })
    (slow {
      alert = "IdrContainerdContainerStartSlow";
      metric = "container_start_seconds";
      summary = "takes more than 5 seconds for 50% of the container starts. Check the machine's CPU, memory and disk load, and NRI plugins.";
    })
  ];
}
