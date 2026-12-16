# Raw RBD volumes for the host-mode worker `name`. Each RBD driver installed
# on the worker imports this and adds its own name.
{
  driverName,
  name,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  service = config.system.services.${name};
  cfg = service.idr.kubernetes-ceph-csi.rawBlock;
  kubelet = service.services.kubelet.systemd.unitName;
  slice = service.idr.slice.name;
  helper = "${name}-raw-block";
  socket = "/run/idr-raw-block/${name}/socket";
  exe = lib.getExe (pkgs.callPackage ./program {});
  # Kubelet looks losetup up in its PATH.
  losetup = pkgs.runCommand "raw-block-losetup-${name}" {nativeBuildInputs = [pkgs.makeBinaryWrapper];} ''
    makeBinaryWrapper ${exe} "$out/bin/losetup" --add-flags "losetup ${socket}"
  '';
  # systemd nests a slice in the slices that its dashes name.
  parts = lib.splitString "-" slice;
  slices = lib.concatImapStrings (n: _: "/${lib.concatStringsSep "-" (lib.take n parts)}.slice") parts;
  settings = pkgs.writeText "raw-block-${name}.json" (builtins.toJSON {
    # Fits lo_file_name, unlike some unit names.
    tag = "idr-raw-block:${builtins.substring 0 40 (builtins.hashString "sha256" name)}";
    kubelet = "${kubelet}.service";
    cgroup = "${slices}/${kubelet}.service";
    slice = "${slice}.slice";
    root = "/var/lib/kubelet";
    losetup = "${losetup}/bin/losetup";
    inherit socket;
    inherit (cfg) drivers;
  });
in {
  imports = [
    {
      key = "ceph-csi-raw-block-${name}";
      config = lib.mkMerge [
        {
          system.services.${name}.imports = [
            (
              {
                config,
                options,
                ...
              }: let
                cfg = config.idr.kubernetes-ceph-csi.rawBlock;
                command = operation: ["${exe}" operation "${settings}"];
              in {
                options.idr.kubernetes-ceph-csi.rawBlock = {
                  enable = lib.mkEnableOption "raw RBD block volumes on this host-mode worker. Its slice may then create and open every RBD device of the machine, and the machine stops probing RBD devices for filesystems, LVM and RAID";
                  drivers = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [];
                    internal = true;
                    description = "CSI drivers whose volumes the host helper accepts.";
                  };
                  capability = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    readOnly = true;
                    description = "Host command that tests the running worker and prints v1 if it supports raw RBD volumes. Exit status 1 means no, 75 not yet known.";
                  };
                };
                config = lib.mkMerge [
                  {idr.kubernetes-ceph-csi.rawBlock.capability = command "capability";}
                  (lib.mkIf cfg.enable {
                    assertions = [
                      {
                        assertion = (config.idr.kubernetes-node.isolation or "host") == "host";
                        message = "Raw RBD volumes on worker ${name} need idr.kubernetes-node.isolation = \"host\".";
                      }
                    ];
                    services.kubelet.systemd.service = {
                      path = lib.mkBefore [losetup];
                      wants = ["${helper}.socket"];
                      after = ["${helper}.socket"];
                      serviceConfig.ExecStartPre = ["${exe} release ${socket}"];
                    };
                  })
                  (lib.optionalAttrs (options.idr ? kubernetes-drain.capabilities) {
                    idr.kubernetes-drain = lib.mkIf cfg.enable {
                      capabilities.raw-rbd = cfg.capability;
                      releaseChecks = [(command "released")];
                    };
                  })
                ];
              }
            )
          ];
        }
        (lib.mkIf cfg.enable {
          boot.kernelModules = ["loop"];
          # runc creates the container's node itself, which takes m.
          systemd.slices.${slice}.sliceConfig.DeviceAllow = ["block-rbd rwm"];
          systemd.sockets.${helper} = {
            description = "Raw block volumes of worker ${name}";
            wantedBy = ["sockets.target"];
            socketConfig = {
              ListenSequentialPacket = socket;
              SocketMode = "0600";
              DirectoryMode = "0700";
              Accept = true;
              MaxConnections = 256;
            };
          };
          systemd.services."${helper}@" = {
            description = "Raw block volume request of worker ${name}";
            # Each request is an instance of its own. Kept after a refusal, it
            # would fail the next deployment of the machine.
            unitConfig.CollectMode = "inactive-or-failed";
            serviceConfig = {
              ExecStart = "${exe} serve ${settings}";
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
          # Whoever writes a raw volume chooses its contents. The host must not
          # activate a volume group found there, which keeps the image mapped,
          # or follow a label or UUID to it.
          services.udev.packages = [
            (pkgs.writeTextDir "lib/udev/rules.d/10-idr-raw-block.rules" ''
              SUBSYSTEM=="block", KERNEL=="rbd[0-9]*", ENV{UDEV_DISABLE_PERSISTENT_STORAGE_RULES_FLAG}="1"
              SUBSYSTEM=="block", KERNEL=="loop[0-9]*", ATTR{loop/backing_file}=="/var/lib/kubelet/plugins/*", ENV{UDEV_DISABLE_PERSISTENT_STORAGE_RULES_FLAG}="1"
            '')
          ];
        })
      ];
    }
  ];
  system.services.${name}.idr.kubernetes-ceph-csi.rawBlock.drivers = [driverName];
}
