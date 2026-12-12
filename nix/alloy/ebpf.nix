# The eBPF profiler: a second Alloy, a unit of the collector's service in its
# network namespace, which profiles every process of the machine as root and
# pushes the profiles to the collector on loopback. The collector, which
# parses what every source sends, gets none of its capabilities, which read
# the memory and files of every process. Its configuration is the same on
# every machine; the collector tells the source of each profile.
{
  lib,
  top,
}: {
  pkgs,
  alloy,
  # The collector's unit.
  unit,
  # Names its directories.
  name,
  # Where the machine has its configuration.
  path,
  port,
  receiverPort,
}: let
  inherit (top.idr-lib.alloy) expr block;
  # Its components are generally available, as is all that it loads.
  features = ["--stability.level=generally-available"];
  http = "http://127.0.0.1:${toString port}";
  rendered = pkgs.writeText "${name}.alloy" (top.idr-lib.alloy.render {
    components =
      import ./processes.nix {inherit block expr;}
      // {
        # It profiles the processes that discovery found, every one but those
        # younger than its last round.
        "pyroscope.ebpf".machine = {
          targets = expr "discovery.relabel.units.output";
          forward_to = [(expr "pyroscope.write.collector.receiver")];
          symb_cache_path = "/var/cache/${name}/symbols";
          # Shares a map with OpenTelemetry's eBPF instrumentation, which
          # does not run here, by pinning it in the machine's BPF file system.
          obi_process_context_enabled = false;
        };
        "pyroscope.write".collector.endpoint = block {
          url = "http://127.0.0.1:${toString receiverPort}";
          # The collector answers once every sink has taken the profiles, or
          # its writes, two attempts of 3s each, have given up.
          remote_timeout = "10s";
          # One attempt: the collector refuses what one sink did not take,
          # while others did, and would get it again.
          max_backoff_retries = 1;
        };
      };
  });
  configuration =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${name}.alloy" {} ''
        ${alloy} validate ${lib.escapeShellArgs features} ${rendered}
        cp ${rendered} $out
      ''
    else rendered;
in {
  inherit configuration;

  service = {
    description = "eBPF profiler of the telemetry collector ${unit}";
    # Its profiles go to the collector from the start.
    after = ["${unit}.service"];
    # The profiler takes most of its arguments only when it starts.
    restartTriggers = [configuration];
    serviceConfig = {
      Type = "exec";
      ExecStart = lib.concatStringsSep " " ([
          alloy
          "run"
          path
          "--storage.path=/run/${name}"
          "--server.http.listen-addr=127.0.0.1:${toString port}"
          "--disable-reporting"
        ]
        ++ features);
      ExecStartPost = top.idr-lib.waitForHttp pkgs "Alloy" "${http}/-/ready";
      Restart = "on-failure";
      RestartSec = "30s";
      # Its capabilities reach the memory and files of every process, which
      # a user of its own would not narrow.
      User = "root";
      RuntimeDirectory = name;
      RuntimeDirectoryMode = "0700";
      CacheDirectory = name;
      CacheDirectoryMode = "0700";
      UMask = "0077";
      # Load eBPF programs and sample with perf events; read every process's
      # memory, files and mappings; raise the limit of locked memory; read
      # the kernel's symbols, which kernel.kptr_restrict = 1 shows to
      # CAP_SYSLOG only.
      CapabilityBoundingSet = [
        "CAP_BPF"
        "CAP_PERFMON"
        "CAP_SYS_PTRACE"
        "CAP_CHECKPOINT_RESTORE"
        "CAP_SYS_RESOURCE"
        "CAP_DAC_READ_SEARCH"
        "CAP_SYSLOG"
      ];
      IPAddressDeny = "any";
      IPAddressAllow = ["localhost"];
      # It reads /proc of every process and the kernel's symbols: no
      # ProtectProc, ProcSubset or ProtectKernelLogs, and no
      # ProtectKernelTunables, which makes /proc/kallsyms inaccessible.
      # Read-only in its place, as root would write the sysctls and the
      # memory of processes through /proc/<pid>/mem.
      ReadOnlyPaths = ["/proc" "/sys"];
      ProtectSystem = "strict";
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectKernelModules = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      # Netlink for the kernel's events of loaded modules, whose symbols it
      # reads again.
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      # process_vm_readv is a system service's, and so is process_vm_writev,
      # which would write into any process.
      SystemCallFilter = ["@system-service" "bpf" "perf_event_open" "~@cpu-emulation" "~@keyring" "~@obsolete" "~@setuid" "~process_vm_writev"];
    };
  };
}
