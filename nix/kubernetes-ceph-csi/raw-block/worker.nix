# Raw RBD volumes for a host-mode worker. Each RBD driver installed on the
# worker imports this and adds its own name.
{
  pkgs,
  driverName,
}: {
  imports = [
    {
      key = "ceph-csi-raw-block";
      imports = [
        ({
          config,
          options,
          lib,
          ...
        }: let
          cfg = config.idr.kubernetes-ceph-csi.rawBlock;
          name = config.systemd.unitName;
          kubelet = config.services.kubelet.systemd.unitName;
          slice = config.idr.slice.name;
          exe = lib.getExe (pkgs.callPackage ./program {});
          # Kubelet looks losetup up in its PATH.
          losetup = pkgs.runCommand "raw-block-losetup-${name}" {nativeBuildInputs = [pkgs.makeBinaryWrapper];} ''
            makeBinaryWrapper ${exe} "$out/bin/losetup" --add-flags "losetup ${cfg.socket}"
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
            inherit (cfg) socket drivers;
          });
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
            socket = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              internal = true;
              description = "Socket of the host helper.";
            };
            helper = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              readOnly = true;
              internal = true;
              description = "Command of the host helper, which the machine runs for each connection to the socket.";
            };
          };
          config = lib.mkMerge [
            {
              idr.kubernetes-ceph-csi.rawBlock = {
                capability = command "capability";
                socket = "/run/idr-raw-block/${name}/socket";
                helper = command "serve";
              };
            }
            (lib.mkIf cfg.enable {
              assertions = [
                {
                  assertion = (config.idr.kubernetes-node.isolation or "host") == "host";
                  message = "Raw RBD volumes on worker ${name} need idr.kubernetes-node.isolation = \"host\".";
                }
              ];
              services.kubelet.systemd.service = {
                path = lib.mkBefore [losetup];
                wants = ["${name}-raw-block.socket"];
                after = ["${name}-raw-block.socket"];
                serviceConfig.ExecStartPre = ["${exe} release ${cfg.socket}"];
              };
            })
            (lib.optionalAttrs (options.idr ? kubernetes-drain.capabilities) {
              idr.kubernetes-drain = lib.mkIf cfg.enable {
                capabilities.raw-rbd = cfg.capability;
                releaseChecks = [(command "released")];
              };
            })
          ];
        })
      ];
    }
  ];
  idr.kubernetes-ceph-csi.rawBlock.drivers = [driverName];
}
