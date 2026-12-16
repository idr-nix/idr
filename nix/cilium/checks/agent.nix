top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    self = top.self;
    bin = "${pkgs.kubernetes}/bin";
    release = lib.importJSON ../release.json;
    # Bootstrap has already installed the new CRDs when this worker switches.
    previous = self.packages.${system}.cilium.override {
      release = release.previous // {inherit (release) crds;};
    };
    allWorkers = {
      east = {
        port = 6443;
        node = "172.22.0.2";
        ip = "10.203.0.2";
      };
      west = {
        port = 6444;
        ip = "10.203.0.3";
        node = "10.203.0.3";
        node6 = "fd31:1::3";
      };
    };
    api = name: {
      server = "https://10.203.0.1:${toString allWorkers.${name}.port}";
      tlsServerName = "api.test";
      caFile = "/run/pki/ca";
      client = {
        cert.path = "/run/pki/${name}.crt";
        certKey.path = "/run/pki/${name}.key";
      };
    };
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    service = config: name: args: let
      dual = args ? node6;
      cni = config.system.services."cilium-${name}".idr.cilium.cni;
      state = "/run/rt${name}";
      ns = {
        join = name;
        confine = false;
      };
      file = (pkgs.formats.toml {}).generate "${name}.toml" {
        version = 3;
        root = "/var/lib/rt${name}";
        state = "${state}/state";
        grpc.address = "${state}/containerd.sock";
        ttrpc.address = "${state}/containerd.ttrpc";
        plugins."io.containerd.nri.v1.nri".socket_path = "${state}/nri.sock";
        plugins."io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
        plugins."io.containerd.cri.v1.runtime".cni.bin_dirs = cni.binDirs;
        plugins."io.containerd.cri.v1.runtime".cni.conf_dir = cni.confDir;
        plugins."io.containerd.cri.v1.runtime".netns_mounts_under_state_dir = true;
        plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runc.options.SystemdCgroup = true;
      };
      slice = {
        enable = true;
        inherit name;
      };
    in {
      "cilium-${name}" = {
        imports = [self.modules.service.cilium-agent];
        idr.network.join = name;
        idr.slice = slice;
        idr.cilium = {
          package = lib.mkIf (name == "east") (lib.mkDefault previous);
          identityFile = "/run/worker-${name}/identity.json";
          api =
            api name
            // lib.optionalAttrs dual {
              client = null;
              tokenFile.path = "/run/agent-token-west/token";
            };
          settings = {
            k8s-require-ipv4-pod-cidr = true;
            enable-ipv6 = dual;
            k8s-require-ipv6-pod-cidr = dual;
            underlay-protocol =
              if dual
              then "ipv6"
              else "ipv4";
            enable-bpf-masquerade = true;
            kube-proxy-replacement = true;
            enable-tcx = lib.mkIf (!dual) false;
            enable-l7-proxy = lib.mkIf (!dual) true;
            devices =
              if dual
              then "idr-mesh"
              else "eth+";
            direct-routing-device =
              if dual
              then "idr-mesh"
              else "eth0";
          };
          drainCheck = [
            (pkgs.writers.writeNu "verify-drain" ''
              ^${pkgs.coreutils}/bin/test -f /run/closed-${name}
              let pods = ^${pkgs.cri-tools}/bin/crictl --config=/dev/null --runtime-endpoint=unix://${state}/containerd.sock pods -q | complete
              if $pods.exit_code != 0 or $pods.stdout != "" { error make {msg: "Drain all sandboxes"} }
            '')
          ];
        };
        systemd.service.wantedBy = lib.mkForce [];
      };
      "rt${name}" = {
        idr.network = ns;
        idr.slice = slice;
        idr.sharedMounts.${cni.sharedMount}.target = "/run/cilium";
        process.argv = ["${pkgs.containerd}/bin/containerd" "--config" (toString file)];
        systemd.service = {
          path = [pkgs.containerd pkgs.runc pkgs.iptables];
          serviceConfig = {
            User = "root";
            Type = "notify";
            BindPaths = ["/var/lib/kl${name}/device-plugins:/var/lib/kubelet/device-plugins"];
            Delegate = true;
            KillMode = "process";
            TasksMax = "infinity";
            RuntimeDirectory = "rt${name}";
            RuntimeDirectoryPreserve = "yes";
            StateDirectory = "rt${name}";
          };
        };
      };
      "kl${name}" = {
        idr.slice = slice;
        idr.network = ns;
        process.argv = [
          "${bin}/kubelet"
          "--config=/run/${name}.json"
          "--kubeconfig=/run/kubeconfig-${name}"
          "--cert-dir=/var/lib/kl${name}/pki"
          "--root-dir=/var/lib/kl${name}"
          "--node-ip=${args.node}${lib.optionalString dual ",${args.node6}"}"
          "--hostname-override=${name}.222222222222.mesh"
          "--v=2"
        ];
        systemd.service = {
          path = [pkgs.util-linux pkgs.iptables pkgs.iproute2 pkgs.kmod];
          wantedBy = lib.mkForce [];
          serviceConfig = {
            User = "root";
            BindPaths = ["/var/lib/kl${name}/device-plugins:/var/lib/kubelet/device-plugins"];
            Delegate = true;
            StateDirectory = "kl${name}";
            Restart = lib.mkForce "no";
          };
        };
      };
    };
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.cilium-agent = pkgs.testers.runNixOSTest {
        name = "cilium-agent";
        nodes.machine = {config, ...}: let
          workers =
            if lib.elem "retired" config.system.nixos.tags
            then removeAttrs allWorkers ["east"]
            else allWorkers;
        in {
          specialisation.upgraded.configuration.system.services.cilium-east.idr.cilium.package = self.packages.${system}.cilium;
          specialisation.retired.configuration.system.nixos.tags = ["retired"];
          specialisation.reassigned.configuration.system.services.cilium-east.idr.cilium.identityFile = lib.mkForce "/run/worker-east/other.json";
          specialisation.netkit.configuration.system.services.cilium-east.idr.cilium.settings.datapath-mode = "netkit";
          imports = with self.modules.nixos; [sops secrets systemd network cilium];
          virtualisation = {
            memorySize = 10240;
            cores = 6;
            diskSize = 16384;
            qemu.options = ["-cpu host"];
          };
          boot.kernelModules = ["overlay" "br_netfilter" "wireguard"];
          environment.systemPackages = with pkgs; [kubernetes kubectl etcd cri-tools containerd runc procps jq openssl iproute2 util-linux curl bpftools iptables];
          environment.etc."probe-image".source = image;
          environment.etc."probe-busybox".source = "${pkgs.busybox}/bin/busybox";
          environment.etc."crds".source = self.packages.${system}.cilium.crds;
          systemd.tmpfiles.rules = ["d /var/lib/kleast/device-plugins 0755 root root" "d /var/lib/klwest/device-plugins 0755 root root" "w /sys/fs/cgroup/cgroup.subtree_control - - - - +hugetlb"];
          networking.nftables.enable = true;
          networking.useDHCP = false;
          networking.hosts.${
            if workers ? east
            then "127.0.0.2"
            else "127.0.0.3"
          } = ["local-api.test"];
          idr.network.physical.enable = true;
          idr.network.namespaces =
            {
              unused.ipv4.address = "10.203.0.4";
              root = {
                ipv4.address = "10.203.0.1";
                links =
                  lib.mapAttrs (_: w: {
                    ipv4.enable = true;
                    inbound.api = {
                      proto = "tcp";
                      port = w.port;
                    };
                  })
                  (workers
                    // {
                      physical = allWorkers.west;
                      unused = allWorkers.west;
                    });
              };
            }
            // lib.mapAttrs (_: w: {ipv4.address = w.ip;}) allWorkers;
          # Keep the slice and namespace alive so that they cannot mask a leaked hook or route.
          system.services =
            lib.concatMapAttrs (service config) workers
            // lib.optionalAttrs (workers ? east) (lib.mapAttrs' (placement: address:
              lib.nameValuePair "cilium-${placement}" {
                imports = [self.modules.service.cilium-agent];
                idr.network = {inherit placement;};
                idr.slice.name = "node${placement}";
                idr.cilium = {
                  nodeName = placement;
                  api = api "west";
                  settings = {
                    enable-ipv6 = false;
                    k8s-require-ipv4-pod-cidr = true;
                    ipv4-node = address;
                    devices = "node0";
                    enable-tcx = lib.mkIf (placement == "root") false;
                    kube-proxy-replacement = lib.mkIf (placement == "physical") true;
                    install-iptables-rules = lib.mkIf (placement == "physical") true;
                    nodeport-addresses = lib.mkIf (placement == "physical") "${address}/32";
                    enable-health-check-nodeport = lib.mkIf (placement == "physical") true;
                  };
                  drainCheck = ["${pkgs.coreutils}/bin/test" "-f" "/run/closed-east"];
                };
                systemd.service.wantedBy = lib.mkForce [];
              }) {
              root = "172.23.0.1";
              physical = "172.23.0.2";
            })
            // {
              cilium-unused = {
                imports = [self.modules.service.cilium-agent];
                idr.network.join = "unused";
                idr.cilium = {
                  nodeName = "unused";
                  api = api "west";
                  settings = {
                    # Its Node has no IPv6 PodCIDR, so the agent never becomes ready.
                    enable-ipv6 = workers ? east;
                    k8s-require-ipv6-pod-cidr = workers ? east;
                    ipv4-node =
                      if workers ? east
                      then "auto"
                      else config.idr.network.addresses.unused.ipv4;
                    devices = "idr-local";
                  };
                  drainCheck = ["${pkgs.coreutils}/bin/test" "-f" "/run/closed-east"];
                };
                systemd.service.wantedBy = lib.mkForce [];
              };
              observer = {
                idr.network.join = "east";
                idr.slice = {
                  enable = true;
                  name = "east";
                };
                process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
              };
            };
          systemd.services =
            {
              etcd-test = {
                wantedBy = ["multi-user.target"];
                serviceConfig.ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/etcd-test --listen-client-urls=http://127.0.0.1:2379 --advertise-client-urls=http://127.0.0.1:2379";
              };
            }
            // lib.mapAttrs' (name: w:
              lib.nameValuePair "api-${name}" {
                serviceConfig.ExecStart = lib.concatStringsSep " " [
                  "${bin}/kube-apiserver"
                  "--etcd-prefix=/${name}"
                  "--secure-port=${toString w.port}"
                  "--etcd-servers=http://127.0.0.1:2379"
                  "--bind-address=10.203.0.1"
                  "--advertise-address=10.203.0.1"
                  "--service-cluster-ip-range=10.96.0.0/16${lib.optionalString (w ? node6) ",fd44::/112"}"
                  "--authorization-mode=AlwaysAllow"
                  "--anonymous-auth=false"
                  "--client-ca-file=/run/pki/ca"
                  "--tls-cert-file=/run/pki/api.crt"
                  "--tls-private-key-file=/run/pki/api.key"
                  "--cert-dir=/run/api-${name}"
                  "--service-account-issuer=https://kubernetes.default.svc"
                  "--service-account-key-file=/run/sa.key"
                  "--service-account-signing-key-file=/run/sa.key"
                  "--disable-admission-plugins=ServiceAccount"
                  "--allow-privileged=true"
                ];
              })
            workers;
        };
        globalTimeout = 600;
        testScript = {nodes, ...}: let
          workers = nodes.machine.system.services;
        in
          ''
            health = ${builtins.toJSON (lib.escapeShellArgs workers.cilium-west.idr.cilium.cni.healthCheck)}
            lifetime = "${workers.cilium-east.idr.cilium.cni.lifetime}"
            old_version = "${previous.version}"
            new_version = "${release.version}"
          ''
          + builtins.readFile ./agent.py;
      };
    };
}
