# A worker in its own user namespace, with the real runtime, containerd and
# kubelet. The settings follow kubernetes-node, whose mesh and Cilium the
# fixture's network and a dummy CNI plugin replace.
{
  self,
  name,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  service = config.system.services.${name};
  rt = service.services.containerd.idr.containerd;
  kl = service.services.kubelet.idr.kubelet;
  kubeletState = service.services.kubelet.idr.stateDirectories.default;
  slots = 3;
  ids = "idr-kubernetes-ids";
  directory = "/run/idr-kubernetes-runtime/${name}";
  namespaces = "${name}-namespaces.service";
  cgroup = "/system.slice/${service.idr.slice.name}.slice/${name}-pods.service";
  program = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.idr-kubernetes-worker;
  # Kubelet looks this user up for its Pod ranges. The host-mode kubelets have
  # no ranges of their own and must not find it.
  accounts = pkgs.writeText "passwd" "root:x:0:0::/:/bin/sh\nkubelet:x:998:998::/:/bin/sh\n";
  layouts = [
    rt.workerLayout
    kl.workerLayout
    {
      owned = [];
      views = [];
      binds = [
        {
          source = accounts;
          target = "/etc/passwd";
          readOnly = true;
        }
      ];
    }
  ];
  settings = pkgs.writeText "worker-${name}.json" (builtins.toJSON (
    lib.genAttrs ["owned" "binds" "views"] (part: lib.concatMap (layout: layout.${part}) layouts)
    // {
      unit = name;
      isolation = "userNamespace";
      transport = "mesh";
      machine = "/etc/${ids}.json";
      identityFile = "/etc/identity/${name}.json";
      maxPods = slots;
      inherit slots;
      units = map (role: "${name}-${role}") ["ids" "namespaces" "pods" "containerd" "kubelet"];
      paths = [kubeletState rt.paths.root];
      devices = "/run/idr-worker-devices/${name}";
      kubelet = {
        unit = "${name}-kubelet";
        inherit (kl.paths) root;
        hostRoot = "${kubeletState}/root";
        clientCertificate = null;
      };
      cri = {
        unit = "${name}-containerd";
        inherit (rt.paths) socket;
        cgroup = "/sys/fs/cgroup${cgroup}";
      };
      cni = {};
      roles = rt.workerLayout.roles // kl.workerLayout.roles;
      kubeletRoot = "${kubeletState}/root";
      initProgram = program;
    }
  ));
  launcher = role: [program "enter" role "${settings}" "--"];
  inside = {
    requires = [namespaces];
    after = [namespaces];
    partOf = [namespaces];
  };
in {
  environment.systemPackages = [pkgs.grpcurl];
  environment.etc = {
    "csi.proto".source = ../../node/api/proto/idr/csi/csi.proto;
    "csi-drained.json".text = builtins.toJSON (map (driver: service.services."csi-${driver}".idr.ceph-csi-node.drained) ["rbd" "cephfs"]);
    "cni/${name}/10-pod.conflist".text = builtins.toJSON {
      inherit name;
      cniVersion = "1.0.0";
      plugins = [
        {
          type = "dummy";
          ipam = {
            type = "host-local";
            subnet = "10.99.0.0/24";
          };
        }
      ];
    };
    "${ids}.json".text = builtins.toJSON {
      pool = [
        {
          first = 524288;
          count = 65536 * 16;
        }
      ];
      excluded = [];
      workers.${name} = {
        inherit slots;
        isolation = "userNamespace";
      };
      defaultSlots = slots;
      stateDirectory = "/var/lib/${ids}";
      metricsFile = "/run/${ids}/metrics.prom";
    };
  };
  # The test machine also runs the storage cluster. A worker alone has no
  # mount.ceph in the system profile to help its driver.
  systemd.services."${name}-csi-cephfs-driver".serviceConfig.InaccessiblePaths = ["/run/current-system/sw/bin"];

  system.services.${name} = {
    options.idr.kubernetes-node = lib.genAttrs ["isolation" "runtimeFile" "namespacesUnit" "transport"] (_:
      lib.mkOption {
        type = lib.types.raw;
      });
    config = {
      idr.kubernetes-node = {
        isolation = "userNamespace";
        runtimeFile = "${directory}.json";
        namespacesUnit = "${name}-namespaces";
        transport.physical = null;
      };
      systemd.services.ids.serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = ids;
        ExecStart = "${program} reserve ${settings}";
      };
      # Holds the cgroup of containerd, its shims and the Pods.
      systemd.services.pods.serviceConfig = {
        Type = "exec";
        User = "root";
        Delegate = true;
        DelegateSubgroup = "holder";
        NotifyAccess = "main";
        TasksMax = "infinity";
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };
      services.namespaces = {
        idr.preset.enable = false;
        idr.network = {
          join = name;
          confine = false;
        };
        idr.slice = {
          enable = true;
          inherit (service.idr.slice) name;
        };
        process.argv = [program "namespaces" "${settings}"];
        systemd.service = {
          requires = ["${name}-ids.service"];
          after = ["${name}-ids.service"];
          serviceConfig = {
            User = "root";
            Type = "notify";
            NotifyAccess = "main";
            KillMode = "process";
            Restart = "on-failure";
            RestartSec = "5s";
          };
        };
      };
      services.containerd = {
        systemd.service =
          inside
          // {
            requires = [namespaces "${name}-pods.service"];
            after = [namespaces "${name}-pods.service"];
            serviceConfig.ExecStopPost = lib.mkBefore ["${program} finish ${settings}"];
          };
        idr.containerd.isolation = {
          inherit launcher;
          cgroup = "/sys/fs/cgroup${cgroup}";
        };
      };
      services.kubelet = {
        systemd.service = inside;
        idr.kubelet = {
          settings.maxPods = slots;
          maxPodsLimit = slots;
          podRanges = {
            inherit directory;
            expose = [program "expose" "${settings}"];
            launcher = launcher "kubelet";
            cgroupRoot = cgroup;
          };
        };
      };
    };
  };
}
