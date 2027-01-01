# The machine's part of the workers' raw RBD volumes.
top: {
  config,
  lib,
  pkgs,
  ...
}: let
  workers = lib.filter (worker: worker.rawBlock.enable) (top.idr-lib.concatMapServices (name: service:
    lib.optional (service.idr ? kubernetes-ceph-csi.rawBlock) {
      inherit name;
      inherit (service.idr.kubernetes-ceph-csi) rawBlock;
      slice = service.idr.slice.name;
    })
  config.system.services);
  unit = worker: "${worker.name}-raw-block";
  each = f: lib.mkMerge (map f workers);
in {
  boot.kernelModules = lib.mkIf (workers != []) ["loop"];
  # runc creates the container's node itself, which takes m.
  systemd.slices = each (worker: {${worker.slice}.sliceConfig.DeviceAllow = ["block-rbd rwm"];});
  systemd.sockets = each (worker: {
    ${unit worker} = {
      description = "Raw block volumes of worker ${worker.name}";
      wantedBy = ["sockets.target"];
      socketConfig = {
        ListenSequentialPacket = worker.rawBlock.socket;
        SocketMode = "0600";
        DirectoryMode = "0700";
        Accept = true;
        MaxConnections = 256;
      };
    };
  });
  systemd.services = each (worker: {
    "${unit worker}@" = {
      description = "Raw block volume request of worker ${worker.name}";
      # Each request is an instance of its own. Kept after a refusal, it
      # would fail the next deployment of the machine.
      unitConfig.CollectMode = "inactive-or-failed";
      serviceConfig = {
        ExecStart = lib.concatStringsSep " " worker.rawBlock.helper;
        StandardInput = "socket";
        StandardOutput = "journal";
        StandardError = "journal";
        RuntimeMaxSec = 60;
        # Read the mounts of kubelet, whose capabilities exceed ours.
        CapabilityBoundingSet = ["CAP_SYS_PTRACE" "CAP_DAC_READ_SEARCH"];
        DevicePolicy = "closed";
        DeviceAllow = ["/dev/loop-control rw" "block-loop r"];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateNetwork = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = "AF_UNIX";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        UMask = "0077";
      };
    };
  });
  # Whoever writes a raw volume chooses its contents. The host must not
  # activate a volume group found there, which keeps the image mapped,
  # or follow a label or UUID to it.
  services.udev.packages = lib.mkIf (workers != []) [
    (pkgs.writeTextDir "lib/udev/rules.d/10-idr-raw-block.rules" ''
      SUBSYSTEM=="block", KERNEL=="rbd[0-9]*", ENV{UDEV_DISABLE_PERSISTENT_STORAGE_RULES_FLAG}="1"
      SUBSYSTEM=="block", KERNEL=="loop[0-9]*", ATTR{loop/backing_file}=="/var/lib/kubelet/plugins/*", ENV{UDEV_DISABLE_PERSISTENT_STORAGE_RULES_FLAG}="1"
    '')
  ];
}
