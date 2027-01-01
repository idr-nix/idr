# Tests of the alerts on RabbitMQ's own metrics: `module`, for its service,
# which promtool runs while a machine with a collector is built, and `metrics`,
# the names that a broker has to expose for the alerts.
let
  # The alert fires from `boundary` percent of the limit upwards, or downwards
  # where the limit is a minimum.
  cases = [
    {
      alert = "IdrRabbitmqMemoryHigh";
      metric = "rabbitmq_process_resident_memory_bytes";
      limit = "rabbitmq_resident_memory_limit_bytes";
      boundary = 90;
      summary = broker: percentage: "${broker} uses ${percentage} of its memory high watermark. At the watermark, the whole cluster blocks publishers.";
    }
    {
      alert = "IdrRabbitmqDiskSpaceLow";
      metric = "rabbitmq_disk_space_available_bytes";
      limit = "rabbitmq_disk_space_available_limit_bytes";
      boundary = 120;
      minimum = true;
      summary = broker: percentage: "The free disk space of ${broker} is ${percentage} of its configured minimum. Below the minimum, the whole cluster blocks publishers.";
    }
    {
      alert = "IdrRabbitmqFileDescriptorsHigh";
      metric = "rabbitmq_process_open_fds";
      limit = "rabbitmq_process_max_fds";
      boundary = 85;
      summary = broker: percentage: "${broker} uses ${percentage} of its file descriptors. Without free ones, it cannot accept connections or open files.";
    }
    {
      alert = "IdrRabbitmqErlangPortsHigh";
      metric = "erlang_vm_ports";
      limit = "erlang_vm_port_limit";
      boundary = 85;
      summary = broker: percentage: "${broker} uses ${percentage} of its Erlang VM ports. Sockets and other I/O need them, and at the limit the broker cannot accept connections.";
    }
    {
      alert = "IdrRabbitmqErlangProcessesHigh";
      metric = "rabbitmq_erlang_processes_used";
      limit = "rabbitmq_erlang_processes_limit";
      boundary = 85;
      summary = broker: percentage: "${broker} uses ${percentage} of its Erlang processes. Connections, channels and queues each need some, and the broker can fail at the limit.";
    }
  ];
in {
  metrics = builtins.concatMap (case: [case.metric case.limit]) cases;

  module = {
    config,
    lib,
    ...
  }: let
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
    inherit (promql) sample;
    unit = config.systemd.unitName;
    scenario = promql.scenario {
      source = unit;
      endpoint = "rabbitmq";
      # A label of the operator's, which the alerts do not have.
      environment = "test";
    };

    threshold = {
      alert,
      metric,
      limit,
      boundary,
      minimum ? false,
      summary,
    }: let
      either = ofMinimum: ofMaximum:
        toString (
          if minimum
          then ofMinimum
          else ofMaximum
        );
      reached = toString boundary;
      normal = either 500 10;
      # From 10m until 30m.
      meanwhile = before: during: "${before}x9 ${during}x19 ${before}x30";
      broker = machine: value: limits:
        [(sample metric {inherit machine;} value)]
        ++ lib.optional (limits != null) (sample limit {inherit machine;} limits);
      fires = map (machine: {
        exp_labels = {
          source = unit;
          inherit machine;
        };
        exp_annotations.summary = summary "RabbitMQ ${unit} on ${machine}" "${reached}%";
      }) ["m1" "m2"];
    in
      scenario {
        inherit alert;
        input = lib.concatLists [
          (broker "m1" (meanwhile normal reached) "100x59")
          # Only the limit changes.
          (broker "m2" "${reached}x59" (meanwhile (either 50 200) "100"))
          # Just short of the boundary, and beyond it for less than five minutes.
          (broker "m3" "${either (boundary + 1) (boundary - 1)}x59" "100x59")
          (broker "m4" "${normal}x9 ${either 1 99}x4 ${normal}x44" "100x59")
          # A limit of zero, and none.
          (broker "m5" "${either 0 1000}x59" "0x59")
          (broker "m6" "${either 0 1000}x59" null)
        ];
        at = {
          "14m" = [];
          "15m" = fires;
          "29m" = fires;
          "30m" = [];
        };
      };
  in {
    _class = "service";
    config.idr.telemetry.alerts.idr-rabbitmq.tests = map threshold cases;
  };
}
