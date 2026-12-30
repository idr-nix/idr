# The node side of one driver for a worker with its own user namespace. The
# worker cannot mount Ceph's filesystems nor map their owners, and must not
# reach the driver, which would mount anything anywhere for it.
{
  pkgs,
  package,
  driverName,
  fsGroupPolicy,
  hostNode,
  endpoint,
  ceph,
  hardening,
  rbd,
  readAffinity,
}: worker: {
  config,
  lib,
  options,
  ...
}: let
  unit = config.systemd.unitName;
  parent = worker.idr.kubernetes-node;
  inherit (worker.services.kubelet.idr.kubelet) credentials;
  inherit (credentials) api;
  run = "/run/${unit}";
  state = "${run}/state";
  tls = api.tlsServerName or null;
  settings = pkgs.writeText "csi-node.json" (builtins.toJSON (endpoint credentials
    // {
      driver = driverName;
      backend = "${run}/driver/csi.sock";
      volumes = "${run}/volumes";
      inherit state fsGroupPolicy;
      metrics = "${run}/metrics.prom";
      worker = parent.runtimeFile;
      credentials = lib.optionals (credentials.mode == "preissued") [api.client.cert.path api.client.certKey.path];
      program = "${package.driver}/bin/cephcsi";
      arguments = "${hostNode}/arguments.json";
      inherit ceph;
    }));
  kubeconfig = pkgs.writeText "csi-kubeconfig.json" (builtins.toJSON {
    apiVersion = "v1";
    kind = "Config";
    clusters = [
      {
        name = "cluster";
        cluster =
          {
            inherit (api) server;
            certificate-authority = "${api.caFile}";
          }
          // lib.optionalAttrs (tls != null) {tls-server-name = tls;};
      }
    ];
    users = [
      {
        name = "node";
        user = lib.genAttrs ["client-certificate" "client-key"] (_: "${state}/driver.pem");
      }
    ];
    contexts = [
      {
        name = "node";
        context = {
          cluster = "cluster";
          user = "node";
        };
      }
    ];
    current-context = "node";
  });
  exe = lib.getExe package.host;
  # The worker's namespaces and Pods can outlive their unit. The programs
  # follow the worker's description instead.
  lifetime = {
    after = ["${parent.namespacesUnit}.service"];
    wantedBy = ["multi-user.target"];
    unitConfig.StartLimitIntervalSec = 0;
  };
  common = hardening.service {
    # Leave User= at its default. With NoNewPrivileges an explicit root loses
    # CAP_SETUID, which the service needs to create files as the worker.
    DynamicUser = false;
    # Mounts and their records outlive the programs and end with the boot.
    RuntimeDirectory = [unit] ++ map (d: "${unit}/${d}") ["state" "driver" "csi"];
    RuntimeDirectoryMode = "0700";
    RuntimeDirectoryPreserve = "yes";
    UMask = "0077";
    Restart = "always";
    RestartSec = "3s";
    ProtectControlGroups = true;
  };
in {
  _class = "service";
  options.idr.ceph-csi-node = {
    drained = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "Host command that returns 0 once no volume of this driver is left on the worker, 1 while some are, and another status when that is unknown.";
    };
    outdated = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "Host command that prints the PersistentVolumes that are staged on the worker with credentials that their Secret no longer holds, one per line, until they are unstaged. Exit status 75 means that a Secret has not been read yet, or that Ceph does not accept what it holds now.";
    };
  };
  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry = {
        metrics.volumes = {
          format = "prometheus";
          file = "${run}/metrics.prom";
        };
        alerts.ceph-csi = import ./alerts.nix {
          inherit lib;
          source = unit;
        };
      };
    })
    {
      idr.ceph-csi-node = {
        drained = [exe "drained" "${settings}"];
        outdated = [exe "outdated" "${settings}"];
      };
      idr.preset.enable = false;
      # Outside the worker's slice, whose limits belong to its Pods.
      idr.slice.enable = false;
      # Both programs work in the worker's or in their own mount namespace.
      idr.network =
        {confine = false;}
        // (
          if parent.transport.physical or null != null
          then {
            placement = "physical";
            units = ["driver"];
          }
          else {
            join = worker.systemd.unitName;
            units = ["driver"];
          }
        );
      idr.sharedMounts."${unit}-volumes" = {
        source = "${run}/volumes";
        create = {
          enable = true;
          group = "root";
          mode = "0700";
          defaultAcl = false;
        };
        propagation = "bidirectional";
        units.driver.propagation = "bidirectional";
      };
      process.argv = [exe "serve" "${settings}"];
      systemd.service =
        lifetime
        // {
          description = "${driverName} for Kubernetes worker ${worker.systemd.unitName}";
          serviceConfig =
            common
            // {
              CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_SYS_CHROOT" "CAP_SYS_PTRACE" "CAP_CHOWN" "CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH" "CAP_FOWNER" "CAP_FSETID" "CAP_SETUID" "CAP_SETGID" "CAP_KILL"];
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
              RestrictNamespaces = "mnt user";
              RestrictSUIDSGID = false; # fsGroup sets SGID on directories.
              SystemCallFilter = ["@system-service" "@mount" "~@keyring" "~@memlock" "~@resources" "~pivot_root" "~userfaultfd"];
              TimeoutStopSec = "20s";
              # Each level of a volume's tree takes two while fsGroup is applied.
              LimitNOFILE = 524288;
            };
        };
      systemd.services.driver =
        lifetime
        // {
          description = "${driverName} node plugin on the host for worker ${worker.systemd.unitName}";
          path = [package.ceph pkgs.util-linux pkgs.e2fsprogs pkgs.xfsprogs pkgs.btrfs-progs pkgs.cryptsetup pkgs.kmod pkgs.coreutils];
          environment =
            {KUBERNETES_CONFIG_PATH = "${kubeconfig}";}
            # The driver reads the Node's labels for read affinity only if this
            # is set. It connects with the kubeconfig all the same. Without
            # read affinity, its start must not depend on the API server.
            // lib.optionalAttrs readAffinity {KUBERNETES_SERVICE_HOST = "kubeconfig";};
          serviceConfig =
            common
            // {
              TasksMax = "infinity";
              ExecStart = "${exe} driver ${settings}";
              # Read the kubelet credential in the worker's mount namespace.
              # Only the RBD driver maps block devices. For encrypted RBD,
              # cryptsetup waits for udev on a shared IPC semaphore.
              CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_SYS_CHROOT" "CAP_SYS_PTRACE" "CAP_DAC_OVERRIDE"];
              RestrictNamespaces = "mnt";
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_ALG"];
              SystemCallFilter = ["@system-service" "@mount" "@keyring" "@memlock" "~pivot_root" "~userfaultfd"];
              PrivateIPC = !rbd;
              PrivateDevices = !rbd;
              DeviceAllow = lib.optionals rbd ["block-rbd rw" "block-device-mapper rw" "/dev/mapper/control rw"];
              ReadWritePaths = lib.optionals rbd ["/sys/bus/rbd" "/sys/devices/rbd"];
              # The driver's fixed paths.
              BindPaths = ["${run}/csi:/csi"];
              # libmount searches fixed helper paths, independently of PATH.
              BindReadOnlyPaths =
                [
                  "${hostNode}/ceph:/etc/ceph"
                  "${hostNode}/config:/etc/ceph-csi-config"
                  "${hostNode}/kms:/etc/ceph-csi-encryption-kms-config"
                ]
                ++ lib.optional (!rbd) "${package.ceph}/bin/mount.ceph:/sbin/mount.ceph";
              TemporaryFileSystem = ["/tmp/csi/keys:mode=0700"];
              PrivateTmp = true;
            };
        };
    }
  ];
}
