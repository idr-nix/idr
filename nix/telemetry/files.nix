# Declared metrics files, copied by root into a directory that the collector
# reads through the group idr-telemetry: a collector without capabilities
# cannot read other services' private directories.
{plan}: {
  config,
  lib,
  pkgs,
  ...
}: let
  copy = pkgs.writers.writeNu "idr-telemetry-files" (builtins.readFile ./copy-files.nu);
  manifest = pkgs.writeText "idr-telemetry-files.json" (builtins.toJSON plan.files);
in {
  config = lib.mkIf plan.collecting {
    idr.privateGroups = [
      {
        name = "idr-telemetry";
        owner = "telemetry collector";
      }
    ];

    systemd.services.idr-telemetry-files = lib.mkIf (plan.files != {}) {
      description = "Copy metrics files for the telemetry collector";
      wantedBy = ["multi-user.target"];
      path = [pkgs.coreutils];
      # The copies stay while a deployment replaces the copier.
      stopIfChanged = false;
      serviceConfig = {
        # A loop, not a timer: a start every 10 seconds would fill the
        # journal and the audit log.
        ExecStart = "${copy} ${plan.filesDirectory} ${manifest}";
        Restart = "always";
        RestartSec = "10s";
        Group = "idr-telemetry";
        UMask = "0027";
        RuntimeDirectory = "idr-telemetry";
        RuntimeDirectoryMode = "0750";
        RuntimeDirectoryPreserve = "restart";
        # Reads the files in the services' private directories.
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
        RestrictAddressFamilies = ["AF_UNIX"];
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
  };
}
