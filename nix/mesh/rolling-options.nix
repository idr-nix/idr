{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options.idr.mesh.rolling = {
    enable = lib.mkEnableOption "coordinated restarts of this mesh workload's main unit";
    drainSeconds = mkOption {
      type = types.ints.unsigned;
      # Mesh DNS records live 5 seconds and their zones reload every second;
      # the rest covers the withdrawal's way through etcd to every machine.
      default = 10;
      description = "Seconds to keep serving cached arrivals after announcing a drain. An observed singleton skips this delay. Application shutdown then uses its usual TimeoutStopSec.";
    };
    admissionTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 480;
      description = "Maximum seconds to wait for permission to withdraw this instance. An unavailable turn cancels the waiting restart and leaves the workload serving; a stop goes ahead without one. A synchronous deployment of several replicas needs time for each of the turns before its own.";
    };
    restartCheck = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = ''
        Command and arguments to run as root on the host after draining,
        before a coordinated restart. Failure or a timeout cancels the
        restart. Ordinary stops skip this check.
      '';
    };
    wait = mkOption {
      type = types.bool;
      default = true;
      description = "Whether a configuration switch waits for this workload's restart. When false, it stages the requested definition and a host worker restarts the running workload under the same turn.";
    };
  };
}
