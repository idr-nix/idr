top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    bin = "${pkgs.kubernetes}/bin";
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      copyToRoot = [
        pkgs.pkgsStatic.busybox
        (pkgs.writeTextFile {
          name = "identity";
          destination = "/www/cgi-bin/name";
          executable = true;
          text = ''
            #!/bin/sh
            echo "Content-Type: text/plain"
            echo
            hostname
          '';
        })
      ];
      config.Entrypoint = ["/bin/busybox" "httpd" "-f" "-p" "8080" "-h" "/www"];
    };
    workers = {
      lan = {
        address = "192.168.1.1";
        device = "eth1";
        base = 524288;
        network.placement = "physical";
      };
      west = {
        address = "172.22.0.2";
        device = "eth0";
        base = 1048576;
        network.join = "west";
      };
    };
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.cilium-broker = pkgs.testers.runNixOSTest {
        name = "cilium-broker";
        nodes.peer = {
          virtualisation.vlans = [1];
          networking.firewall.enable = false;
          environment.systemPackages = [pkgs.python3 pkgs.curl];
        };
        nodes.host = {config, ...}: {
          imports = with self.modules.nixos; [sops secrets systemd network cilium];
          virtualisation = {
            memorySize = 5120;
            cores = 4;
            diskSize = 8192;
            vlans = [1];
            qemu.options = ["-cpu host"];
          };
          # Cover changes to the kernel's BTF files. The agent check
          # exercises the default kernel.
          boot.kernelPackages = pkgs.linuxPackages_latest;
          boot.kernelModules = ["overlay" "br_netfilter"];
          boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 0;
          networking.nftables.enable = true;
          environment.systemPackages = with pkgs; [kubernetes kubectl containerd runc cri-tools iptables nftables jq openssl iproute2 util-linux curl python3];
          environment.etc = {
            probe-image.source = image;
            crds.source = self.packages.${system}.cilium.crds;
            "request.py".source = ./request.py;
          };
          idr.network.physical = {
            enable = true;
            extraInputRules = ''
              iifname "to-west" udp dport 8472 accept
            '';
            extraForwardRules = ''
              iifname { "lxc*", "cilium_*" } accept
              oifname { "lxc*", "cilium_*" } accept
            '';
          };
          idr.network.namespaces = {
            west.ipv4.address = "10.203.0.3";
            root = {
              ipv4.address = "10.203.0.1";
              links = lib.genAttrs ["physical" "west"] (_: {
                ipv4.enable = true;
                inbound.api = {
                  proto = "tcp";
                  port = 6443;
                };
              });
            };
          };
          system.services = lib.mapAttrs' (name: w:
            lib.nameValuePair "cilium-${name}" {
              imports = [self.modules.service.cilium-agent];
              idr.network = w.network;
              idr.slice.name = "node${name}";
              idr.cilium = {
                broker = {
                  enable = true;
                  registration = "/run/worker/${name}/worker.json";
                };
                nodeName = name;
                api = {
                  server = "https://10.203.0.1:6443";
                  tlsServerName = "api.test";
                  caFile = "/run/pki/ca";
                  client = {
                    cert.path = "/run/pki/agent.crt";
                    certKey.path = "/run/pki/agent.key";
                  };
                };
                settings = {
                  prometheus-serve-addr = lib.mkIf (name == "west") "127.0.0.1:937";
                  enable-ipv6 = false;
                  ipv4-node = w.address;
                  devices = w.device;
                  direct-routing-device = w.device;
                  k8s-require-ipv4-pod-cidr = true;
                  routing-mode = "tunnel";
                  tunnel-protocol = "vxlan";
                  underlay-protocol = "ipv4";
                  kube-proxy-replacement = true;
                  install-iptables-rules = true;
                  enable-ipv4-masquerade = true;
                  enable-bpf-masquerade = true;
                  nodeport-addresses = "${w.address}/32";
                };
                drainCheck = ["${pkgs.coreutils}/bin/true"];
              };
              # As on a machine with a telemetry collector.
              idr.telemetry.collecting = lib.mkForce true;
              systemd.service.wantedBy = lib.mkForce [];
            })
          workers;
          systemd.services =
            lib.mapAttrs' (name: w: let
              inherit (config.system.services."cilium-${name}".idr.cilium) cni broker;
              containerd = (pkgs.formats.toml {}).generate "worker-${name}.toml" {
                version = 3;
                plugins."io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
                plugins."io.containerd.cri.v1.runtime" = {
                  disable_apparmor = true;
                  disable_hugetlb_controller = true;
                  restrict_oom_score_adj = true;
                  cni = {
                    bin_dirs = cni.binDirs;
                    conf_dir = cni.confDir;
                  };
                };
              };
            in
              lib.nameValuePair "worker-${name}" {
                requires = [broker.worker.unit];
                after = [broker.worker.unit];
                path = [pkgs.util-linux];
                environment.NETWORK = config.systemd.services."cilium-${name}".serviceConfig.NetworkNamespacePath;
                serviceConfig = {
                  ExecStart = "${pkgs.python3}/bin/python3 -u ${./worker.py} ${name} ${toString w.base} 524288 ${broker.worker.source} ${containerd}";
                  NetworkNamespacePath = config.systemd.services."cilium-${name}".serviceConfig.NetworkNamespacePath;
                  Slice = "node${name}.slice";
                  Delegate = true;
                  KillMode = "mixed";
                  LimitMEMLOCK = "infinity";
                };
              })
            workers
            // {
              etcd-test = {
                wantedBy = ["multi-user.target"];
                serviceConfig.ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/etcd-test --listen-client-urls=http://127.0.0.1:2379 --advertise-client-urls=http://127.0.0.1:2379";
              };
              api.serviceConfig.ExecStart = lib.concatStringsSep " " [
                "${bin}/kube-apiserver"
                "--etcd-servers=http://127.0.0.1:2379"
                "--bind-address=10.203.0.1"
                "--advertise-address=10.203.0.1"
                "--service-cluster-ip-range=10.96.0.0/16"
                "--authorization-mode=AlwaysAllow"
                "--anonymous-auth=false"
                "--client-ca-file=/run/pki/ca"
                "--tls-cert-file=/run/pki/api.crt"
                "--tls-private-key-file=/run/pki/api.key"
                "--cert-dir=/run/api"
                "--service-account-issuer=https://kubernetes.default.svc"
                "--service-account-key-file=/run/pki/sa.key"
                "--service-account-signing-key-file=/run/pki/sa.key"
                "--disable-admission-plugins=ServiceAccount"
              ];
            };
        };
        globalTimeout = 1800;
        testScript = {nodes, ...}:
          ''
            views = ${builtins.toJSON (lib.mapAttrs (name: _: nodes.host.system.services."cilium-${name}".idr.cilium.broker.worker.source) workers)}
            bases = ${builtins.toJSON (lib.mapAttrs (_: w: w.base) workers)}
          ''
          + builtins.readFile ./broker.py;
      };
    };
}
