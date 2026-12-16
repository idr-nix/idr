top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    k = top.idr-lib.kubernetes;
    bin = "${pkgs.kubernetes}/bin";
    ips = {
      east = "10.203.0.2";
      west = "10.203.0.3";
    };
    west6 = "fd12:3456::3";
    dns6 = "fd12:96::a";
    node = name: "${name}.222222222222.mesh";
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    pki = "/var/lib/fixture";
    secret = file: {
      path = "${pki}/${file}";
      group = "root";
      reloadTarget = "fixture.target";
      restartTarget = "fixture.target";
    };
    pair = name: {
      cert = secret "${name}.crt";
      certKey = secret "${name}.key";
    };
    # Rotate public test leaves through the same SOPS paths. The previous
    # generation remains mounted, so an inode watch alone misses the swap.
    retained = host: {
      system.nixos.tags = ["ipv6"];
      system.services.west.services.kubelet.idr.kubelet.credentials = {
        mode = lib.mkForce "automatic";
        api.client = lib.mkForce null;
        api.tokenFile = secret "bootstrap.token";
      };
      system.services.west.services.kubelet.idr.kubelet.settings.clusterDNS = lib.mkForce [dns6];
      sops.keepGenerations = 2;
      system.services.west.services.kubelet.idr.kubelet.credentials.serving = let
        source = key: {
          inherit key;
          sopsFile = ../../etcd/checks/fixtures/initial.enc.json;
        };
      in
        lib.mkForce {
          cert = source "${host}-cert";
          certKey = source "${host}-cert-key";
        };
    };
    fixed = {
      imports = [(retained "beta")];
      system.services.east.services.kubelet.idr.kubelet = {
        identityFile = lib.mkForce null;
        nodeName = node "east";
        nodeIPs = [ips.east];
      };
    };
    worker = ipv6Only: name: ip: {config, ...}: let
      identity = pkgs.writeText "identity.json" (builtins.toJSON {
        version = 1;
        nodeName = node name;
        nodeIPs = lib.optional (name == "west") west6 ++ lib.optional (name != "west" || !ipv6Only) ip;
      });
      directory = "${name}-identity";
      identityFile = "/run/${directory}/identity.json";
      runtime = config.services.runtime;
      kubelet = config.services.kubelet.idr.kubelet;
      placement = {
        idr.network = {
          join = name;
          confine = false;
        };
        idr.slice = {
          enable = true;
          name = lib.mkIf (name == "east") "workers-east";
        };
      };
      socket = "/run/${name}-runtime/ctr.sock";
      file = (pkgs.formats.toml {}).generate "${name}.toml" {
        version = 4;
        root = "/var/lib/${name}-runtime";
        state = "/run/${name}-runtime/state";
        plugins."io.containerd.server.v1.grpc".address = socket;
        plugins."io.containerd.server.v1.ttrpc".address = "${socket}.ttrpc";
        plugins."io.containerd.nri.v1.nri".socket_path = "${socket}.nri";
        plugins."io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
        plugins."io.containerd.cri.v1.runtime" = {
          cni.bin_dirs = ["${pkgs.cni-plugins}/bin"];
          cni.conf_dir = "/etc/cni/${name}";
          netns_mounts_under_state_dir = true;
          containerd.runtimes.runc.options.SystemdCgroup = true;
        };
      };
    in {
      # The grouping parent has no process.
      systemd.service.enable = false;
      systemd.services.identity.serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = directory;
        RuntimeDirectoryMode = "0700";
        ExecStart = [
          "${pkgs.coreutils}/bin/install -m600 ${identity} ${identityFile}.tmp"
          "${pkgs.coreutils}/bin/mv ${identityFile}.tmp ${identityFile}"
        ];
      };
      services.runtime = {
        imports = [placement];
        idr.slice.name = config.services.kubelet.idr.slice.name;
        idr.sharedMounts = kubelet.runtimeMounts;
        process.argv = ["${pkgs.containerd}/bin/containerd" "--config" (toString file)];
        systemd.service = {
          path = [pkgs.containerd pkgs.runc pkgs.iptables];
          serviceConfig = {
            User = "root";
            Type = "notify";
            Delegate = true;
            KillMode = "process";
            RuntimeDirectory = "${name}-runtime";
            RuntimeDirectoryPreserve = "yes";
            StateDirectory = "${name}-runtime";
          };
        };
      };
      services.kubelet = {
        imports = [placement top.self.modules.service.kubelet];
        idr.dataDirs.default = lib.mkIf (name == "east") {
          path = "/srv/east";
          requiredMount = true;
        };
        systemd.service = {
          wants = ["${runtime.systemd.unitName}.service"];
          requires = ["${name}-identity.service"];
          after = ["${runtime.systemd.unitName}.service" "${name}-identity.service"];
        };
        idr.kubelet = {
          inherit identityFile;
          credentials =
            {
              api = {
                server = "https://10.203.0.1:6443";
                tlsServerName = "api.test";
                caFile = "${pki}/api-ca.crt";
                client = pair name;
              };
              clientCAFile = "${pki}/caller-ca.crt";
              issuers = {
                client = "${pki}/node-ca.crt";
                serving = "${pki}/serving-ca.crt";
              };
            }
            // lib.optionalAttrs (name == "west") {
              mode = "preissued";
              serving = pair "west-serving";
            };
          settings = {
            containerRuntimeEndpoint = "unix://${socket}";
            enableServer = true;
            address = lib.mkIf (name == "west") west6;
            clusterDNS = lib.optional (name == "west") dns6 ++ ["10.96.0.10"];
            clusterDomain = "cluster.local";
            cpuManagerPolicy = lib.mkIf (name == "east") "static";
            systemReserved.cpu = "2";
            nodeStatusUpdateFrequency = "5s";
          };
          flags.node-labels = "test.idr/worker=${name}";
          flags.config-dir = lib.mkIf (name == "east") "/run/east-budget";
        };
      };
    };
  in {
    checks.kubelet = pkgs.testers.runNixOSTest {
      name = "kubelet";
      imports = [top.self.modules.nixosTest.sops-key];
      nodes.machine = {config, ...}: {
        imports = with top.self.modules.nixos; [sops secrets systemd network kubelet];
        virtualisation = {
          cores = 4;
          memorySize = 4608;
          diskSize = 8192;
          writableStore = true;
          emptyDiskImages = [512];
        };
        specialisation.move.configuration.system.services.east.services.kubelet.idr.kubelet.settings.containerRuntimeEndpoint = lib.mkForce "unix:///run/other.sock";
        specialisation.reserve.configuration.system.services.east.services.kubelet.idr.kubelet.settings.kubeReserved.cpu = "1";
        specialisation.refresh.configuration = {
          systemd.services.east-kubelet-storage.serviceConfig.ExecStart = lib.mkForce "${pkgs.busybox}/bin/true";
          system.services.west.services.kubelet.idr.slice.settings.CPUQuota = "300%";
        };
        specialisation.first.configuration = retained "alpha";
        specialisation.second.configuration = retained "beta";
        specialisation.fixed.configuration = fixed;
        specialisation.policy.configuration = {
          imports = [fixed];
          system.services.east.services.kubelet.idr.kubelet.settings.cpuManagerPolicy = lib.mkForce "none";
        };
        networking.hostId = "deadbeef";
        boot.supportedFilesystems = ["zfs"];
        boot.kernelModules = ["overlay" "br_netfilter" "zfs"];
        idr.mountProviders."/srv/east".unit = "pool.service";
        systemd.services.pool = {
          after = ["dev-vdb.device" "systemd-modules-load.service"];
          requires = ["dev-vdb.device"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${config.boot.zfs.package}/bin/zpool create -f -o cachefile=none -m /srv/east worker /dev/vdb";
          };
        };
        environment.systemPackages = with pkgs; [kubectl cri-tools containerd openssl iproute2 util-linux jq curl];
        environment.etc =
          {
            "fixture-image".source = image;
            "fixture-busybox".source = "${pkgs.busybox}/bin/busybox";
            "fixture-rbac.json".text = builtins.toJSON {
              apiVersion = "v1";
              kind = "List";
              items = k.enrollmentBindings [(node "east")];
            };
            "fixture-paths.json".text = builtins.toJSON (lib.mapAttrs (name: _: config.system.services.${name}.services.kubelet.idr.kubelet.paths) ips);
            "fixture-serving".text = config.system.services.west.services.kubelet.idr.kubelet.credentials.serving.cert.path;
          }
          // lib.mapAttrs' (name: _:
            lib.nameValuePair "cni/${name}/10-loopback.conflist" {
              text = builtins.toJSON {
                inherit name;
                cniVersion = "1.0.0";
                plugins = [{type = "loopback";}];
              };
            })
          ips;
        networking.nftables.enable = true;
        idr.network.namespaces =
          {
            root = {
              ipv4.address = "10.203.0.1";
              links =
                lib.mapAttrs (_: _: {
                  ipv4.enable = true;
                  inbound.api = {
                    proto = "tcp";
                    port = 6443;
                  };
                })
                ips;
            };
          }
          // lib.mapAttrs (name: ip: {
            ipv4.address = ip;
            ipv6.address = lib.mkIf (name == "west") west6;
            links.root.inbound.kubelet = {
              proto = "tcp";
              port = 10250;
            };
          })
          ips;
        system.services = lib.mapAttrs (worker (lib.elem "ipv6" config.system.nixos.tags)) ips;
        systemd.slices.workers-east = {
          # DeviceAllow resolves /dev/zfs when the slice starts.
          after = ["systemd-modules-load.service"];
          sliceConfig = {
            DevicePolicy = "closed";
            DeviceAllow = ["/dev/kmsg r" "/dev/zfs rw" "char-pts rw"];
          };
        };
        systemd.tmpfiles.rules = [
          "d /run/east-budget 0700 root root -"
          "C /run/east-budget/worker.conf 0600 root root - ${pkgs.writeText "budget.conf" (builtins.toJSON {
            apiVersion = "kubelet.config.k8s.io/v1beta1";
            kind = "KubeletConfiguration";
            maxPods = 42;
          })}"
        ];
        systemd.targets.fixture = {};
        systemd.services.etcd-test = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/etcd-test --listen-client-urls=http://127.0.0.1:2379 --advertise-client-urls=http://127.0.0.1:2379";
        };
        systemd.services.api.serviceConfig.ExecStart = lib.concatStringsSep " " [
          "${bin}/kube-apiserver"
          "--etcd-servers=http://127.0.0.1:2379"
          "--bind-address=10.203.0.1"
          "--advertise-address=10.203.0.1"
          "--service-cluster-ip-range=10.96.0.0/16,fd12:96::/112"
          "--authorization-mode=Node,RBAC"
          "--enable-admission-plugins=NodeRestriction"
          "--client-ca-file=${pki}/clients.crt"
          "--tls-cert-file=${pki}/api.crt"
          "--tls-private-key-file=${pki}/api.key"
          "--kubelet-client-certificate=${pki}/caller.crt"
          "--kubelet-client-key=${pki}/caller.key"
          "--kubelet-certificate-authority=${pki}/serving-ca.crt"
          "--kubelet-preferred-address-types=InternalIP"
          "--service-account-issuer=https://kubernetes.default.svc"
          "--service-account-key-file=${pki}/sa.key"
          "--service-account-signing-key-file=${pki}/sa.key"
        ];
        systemd.services.signer.serviceConfig.ExecStart = lib.concatStringsSep " " [
          "${bin}/kube-controller-manager"
          "--kubeconfig=${pki}/admin"
          "--authentication-kubeconfig=${pki}/admin"
          "--authorization-kubeconfig=${pki}/admin"
          "--controllers=csrapproving,csrsigning,serviceaccount"
          "--leader-elect=false"
          "--cluster-signing-kubelet-client-cert-file=${pki}/node-ca.crt"
          "--cluster-signing-kubelet-client-key-file=${pki}/node-ca.key"
          "--cluster-signing-kubelet-serving-cert-file=${pki}/serving-ca.crt"
          "--cluster-signing-kubelet-serving-key-file=${pki}/serving-ca.key"
        ];
      };
      testScript = builtins.readFile ./worker.py;
    };
  };
}
