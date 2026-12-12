# Grafana Beyla, a unit of the collector's service in its network namespace,
# as root with the capabilities that Beyla needs. Beyla traces the requests
# of the processes that the selectors match and measures them with eBPF. It
# sends its spans to the collector on loopback and serves its metrics there,
# and the collector gives each the unit of its process.
#
# A span names its process only in service.instance.id, `<host>:<pid>`, which
# the process's own OTEL_RESOURCE_ATTRIBUTES can replace. Beyla takes as the
# host a random prefix that the collector draws at each start and that no
# other process reads: a span whose ID lacks it names no process, and is
# dropped. A series names its process in `instance`, which the process cannot
# set, with the same prefix.
{lib}: {
  pkgs,
  package,
  # The collector's unit.
  unit,
  # Where the machine has the configuration.
  path,
  # The collector's file of the prefix, as BEYLA_HOSTNAME.
  environmentFile,
  tracesPort,
  metricsPort,
  # Beyla's configuration of the user.
  settings,
  # The selectors of the sources.
  instrument,
  goMemoryLimit,
  # Whether the collector takes spans and metrics.
  traces,
  metrics,
}: let
  # JSON, which is YAML too.
  configuration = pkgs.writeText "beyla.yaml" (builtins.toJSON (lib.recursiveUpdate settings ({
      discovery.instrument = instrument;
      # Beyla's own, which the collector pulls as its own, and which tell
      # whether Beyla runs.
      internal_metrics = {
        exporter = "prometheus";
        prometheus = {
          port = metricsPort;
          path = "/internal/metrics";
        };
      };
    }
    // lib.optionalAttrs traces {
      otel_traces_export = {
        endpoint = "http://127.0.0.1:${toString tracesPort}";
        protocol = "grpc";
      };
    }
    // lib.optionalAttrs metrics {
      prometheus_export = {
        port = metricsPort;
        path = "/metrics";
      };
    })));
in {
  inherit configuration;

  service = {
    description = "eBPF instrumentation of the telemetry collector ${unit}";
    # It reads the prefix that the collector draws when it starts, and
    # sends to it from the start.
    after = ["${unit}.service"];
    requires = ["${unit}.service"];
    partOf = ["${unit}.service"];
    # Beyla takes its configuration only when it starts.
    restartTriggers = [configuration];
    environment =
      {
        # The unit reaches no cloud's metadata service, whose AWS client
        # would retry until Beyla gives up on it, 2 s into each start.
        AWS_EC2_METADATA_DISABLED = "true";
      }
      // lib.optionalAttrs (goMemoryLimit != null) {GOMEMLIMIT = goMemoryLimit;};
    serviceConfig = {
      Type = "exec";
      ExecStart = "${lib.getExe package} -config ${path}";
      EnvironmentFile = environmentFile;
      Restart = "on-failure";
      RestartSec = "30s";
      # Beyla logs the prefix when it starts.
      LogFilterPatterns = "~hostNamePIDDecorator";
      # Its capabilities reach the memory and files of every process, which
      # a user of its own would not narrow.
      User = "root";
      UMask = "0077";
      # Load eBPF programs and attach them with perf events; read every
      # process's memory, files and mappings; raise the limit of locked
      # memory; open the packet socket of its socket filter, without which
      # Beyla instruments nothing, and which the collector's service lets it
      # keep in the mesh.
      CapabilityBoundingSet = [
        "CAP_BPF"
        "CAP_PERFMON"
        "CAP_SYS_PTRACE"
        "CAP_CHECKPOINT_RESTORE"
        "CAP_SYS_RESOURCE"
        "CAP_DAC_READ_SEARCH"
        "CAP_NET_RAW"
      ];
      # Beyla serves its metrics on every address of the namespace; it
      # answers on loopback only.
      IPAddressDeny = "any";
      IPAddressAllow = ["localhost"];
      # It reads /proc of every process: no ProtectProc or ProcSubset.
      # Read-only, as root would write the sysctls and the memory of
      # processes through /proc/<pid>/mem.
      ReadOnlyPaths = ["/proc" "/sys"];
      ProtectSystem = "strict";
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET"];
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      SystemCallFilter = ["@system-service" "bpf" "perf_event_open" "~@cpu-emulation" "~@keyring" "~@obsolete" "~@setuid" "~process_vm_writev"];
    };
  };
}
