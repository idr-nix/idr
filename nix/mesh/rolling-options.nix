{
  config,
  lib,
  ...
}: let
  cfg = config.idr.mesh.rolling;
  limit = types.nullOr (types.either types.ints.unsigned (types.strMatching "(0|[1-9][0-9]?|100)%"));
  inherit (lib) mkOption types;
in {
  config.assertions = lib.mkIf config.idr.mesh.enable [
    {
      assertion = (cfg.minReady == null) != (cfg.maxUnavailable == null);
      message = "Set exactly one of idr.mesh.rolling.minReady and idr.mesh.rolling.maxUnavailable.";
    }
  ];
  options.idr.mesh.rolling = {
    minReady = mkOption {
      type = limit;
      default = null;
      example = "60%";
      description = "Minimum number of other ready replicas for a restart. A percentage of registered replicas rounds up. Mutually exclusive with maxUnavailable.";
    };
    maxUnavailable = mkOption {
      type = limit;
      default =
        if cfg.minReady == null
        then 1
        else null;
      defaultText = lib.literalExpression "if minReady == null then 1 else null";
      example = "30%";
      description = "Maximum unavailable replicas, counting each replica with a restart reservation from withdrawal until its replacement is ready. A percentage of registered replicas rounds down.";
    };
    maxConcurrency = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 1;
      description = ''
        Additional limit on simultaneous restart reservations for this service.
        By default the availability policy alone determines how many replicas
        can restart together. Set this to 1 when each restart check must see
        the result of the previous restart.
      '';
    };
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
      description = "Maximum seconds to wait for permission to withdraw this instance. If the limit is reached, a restart is cancelled and the workload keeps serving. An explicit stop proceeds anyway.";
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
      type = types.nullOr types.ints.unsigned;
      default = null;
      example = 10;
      description = ''
        How long a deployment waits for the old process to exit.
        Null waits for the full restart. Zero queues it in the background.
        A positive number of seconds starts at shutdown, after admission
        and routing grace. If the process exits in time, the deployment
        waits for startup and any required health checks as with null.
        Otherwise systemd continues the same restart in the background.
      '';
    };
  };
}
