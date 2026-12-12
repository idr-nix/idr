# Declared log files, each followed by a unit of the machine that writes the
# lines that the file gains to its standard output. The file's source claims
# the unit, so the lines are the source's journal: they take its routes,
# identity and journal buffer, as the program's own output does.
{plan}: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  follow = lib.getExe (pkgs.callPackage ./follow {});
  # The followers' positions, which a reboot keeps: without one, a file in a
  # dynamic user's state directory, which is at its path only once the
  # service starts, would be taken for a new one and read from its start.
  positions = "idr-telemetry-logs";
  unit = follower: {
    description = "Telemetry of ${follower.source}: the log file ${follower.file}";
    wantedBy = ["multi-user.target"];
    # Up before the source's services and down after them, and after the
    # local file systems: a file that a mount brings would otherwise be
    # taken for a new one and read from its start. Without the default
    # dependencies, the order before the services closes no cycle with one
    # that starts before basic.target.
    unitConfig.DefaultDependencies = false;
    after = ["local-fs.target"];
    before = ["shutdown.target"] ++ follower.before;
    conflicts = ["shutdown.target"];
    serviceConfig = {
      Type = "exec";
      ExecStart = utils.escapeSystemdExecArgs [follow follower.file "/var/lib/${positions}/${follower.unit}/position.json"];
      Restart = "always";
      RestartSec = "5s";
      SyslogIdentifier = follower.name;
      # The follower gives every line its priority.
      SyslogLevelPrefix = true;
      StateDirectory = "${positions}/${follower.unit}";
      StateDirectoryMode = "0700";
      UMask = "0077";
      # Reads the file in the service's private directory.
      CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateNetwork = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictAddressFamilies = "none";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      SystemCallFilter = ["@system-service"];
    };
  };
in {
  config = lib.mkMerge [
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf (plan.followers != [] && config.idr.preset.impermanence.enable or false) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = [
          {
            directory = "/var/lib/${positions}";
            user = "root";
            group = "root";
            mode = "0700";
          }
        ];
      };
    })
    {
      systemd.services = lib.listToAttrs (map (follower: lib.nameValuePair follower.unit (unit follower)) plan.followers);
    }
  ];
}
