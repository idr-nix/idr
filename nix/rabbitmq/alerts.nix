# The default alerts on RabbitMQ's own metrics.
{unit}: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) telemetry;
  own = ''source=${builtins.toJSON unit},endpoint="rabbitmq"'';
  broker = "RabbitMQ {{ $labels.source }} on {{ $labels.machine }}";
  percentage = "{{ $value | humanizePercentage }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  # Of the limit that the broker itself reports. Without a positive one there
  # is no result.
  ofLimit = metric: limit: "${metric}{${own}} / (${limit}{${own}} > 0)";
  highest = ratio: "max by (machine, source) (${ratio})";
  lowest = ratio: "min by (machine, source) (${ratio})";
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting. Only scraped metrics
  # have the declaration's name as their endpoint.
  config.idr.telemetry.alerts = lib.mkIf (telemetry.collecting && (telemetry.metrics.rabbitmq.tcp or null) != null) {
    idr-rabbitmq.rules = defaults {
      IdrRabbitmqMemoryHigh = {
        expr = "${highest (ofLimit "rabbitmq_process_resident_memory_bytes" "rabbitmq_resident_memory_limit_bytes")} >= 0.9";
        for = "5m";
        annotations.summary = "${broker} uses ${percentage} of its memory high watermark. At the watermark, the whole cluster blocks publishers.";
      };
      IdrRabbitmqDiskSpaceLow = {
        expr = "${lowest (ofLimit "rabbitmq_disk_space_available_bytes" "rabbitmq_disk_space_available_limit_bytes")} <= 1.2";
        for = "5m";
        annotations.summary = "The free disk space of ${broker} is ${percentage} of its configured minimum. Below the minimum, the whole cluster blocks publishers.";
      };
      IdrRabbitmqFileDescriptorsHigh = {
        expr = "${highest (ofLimit "rabbitmq_process_open_fds" "rabbitmq_process_max_fds")} >= 0.85";
        for = "5m";
        annotations.summary = "${broker} uses ${percentage} of its file descriptors. Without free ones, it cannot accept connections or open files.";
      };
      IdrRabbitmqErlangPortsHigh = {
        expr = "${highest (ofLimit "erlang_vm_ports" "erlang_vm_port_limit")} >= 0.85";
        for = "5m";
        annotations.summary = "${broker} uses ${percentage} of its Erlang VM ports. Sockets and other I/O need them, and at the limit the broker cannot accept connections.";
      };
      IdrRabbitmqErlangProcessesHigh = {
        expr = "${highest (ofLimit "rabbitmq_erlang_processes_used" "rabbitmq_erlang_processes_limit")} >= 0.85";
        for = "5m";
        annotations.summary = "${broker} uses ${percentage} of its Erlang processes. Connections, channels and queues each need some, and the broker can fail at the limit.";
      };
    };
  };
}
