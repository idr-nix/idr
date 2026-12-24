# Promotion can continue after local startup. Keep it under systemd with
# the same private data directory and network as the member.
{
  top,
  lib,
  unit,
  cfg,
  node,
  parameters,
}: let
  user = "etcd-${top.idr-lib.shortHash 16 unit}";
  worker = command: {
    after = ["${unit}.service"];
    partOf = ["${unit}.service"];
    wantedBy = ["${unit}.service"];
    environment =
      {
        ETCD_DATA_DIR = "/var/lib/${unit}";
      }
      // lib.optionalAttrs (cfg.settings ? wal-dir) {
        ETCD_WAL_DIR = toString (cfg.settings.wal-dir.path or cfg.settings.wal-dir);
      };
    serviceConfig = {
      Type = "exec";
      ExecStart = command;
      Restart = "on-failure";
      RestartSec = "5s";
      RemainAfterExit = true;
    };
  };
in {
  inherit user;
  promote = action: groups:
    lib.recursiveUpdate (worker "${node} ${action} ${parameters}") {
      description = "Promote etcd member ${unit}";
      serviceConfig = {
        User = user;
        StateDirectory = unit;
        StateDirectoryMode = "0700";
        SupplementaryGroups = groups;
      };
    };
  # Only root can update the enrollment kept outside the member's data.
  confirm =
    worker "+${node} confirm ${parameters}"
    // {
      description = "Confirm etcd enrollment of ${unit}";
    };
}
