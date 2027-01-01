top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    apiID = "aaaaaaaaaaaa";
    pool = "bbbbbbbbbbbb";
    pki = "/run/fixture";
    secret = file: {path = "${pki}/${file}";};
    leaf = name: {
      cert = secret "${name}.crt";
      certKey = secret "${name}.key";
    };
    caFile = "${pki}/ca.crt";
    client = name: {
      inherit caFile;
      server = "https://127.0.0.1:6443";
      client = leaf name;
    };
    image = pkgs.dockerTools.buildImage {
      name = "local.test/extension";
      tag = "v1";
      config.Entrypoint = ["${pkgs.python3}/bin/python3"];
    };
    check = physical:
      pkgs.testers.runNixOSTest ({
        meshFixture,
        config,
        ...
      }: let
        psk = meshFixture.secret "psk";
        ports = port: {
          "tcp-${toString port}" = {
            inherit port;
            proto = "tcp";
          };
        };
        advertiseAddress = "10.200.0.1";
        # Exercise the limit on the worker that shares its API proxy with Pods.
        limit = 16;
        drainPort = 9444;
        gateway = "dddddddddddd";
        gatewayPort =
          if physical
          then 443
          else 9443;
        serviceCIDR = "10.96.0.0/16";
        serviceClusterIPRange = serviceCIDR + lib.optionalString (!physical) ",fd44::/112";
        podCIDRs = ["10.61.0.0/16"] ++ lib.optional (!physical) "fd63::/96";
        network = {
          inherit podCIDRs;
          advertisements = "10.200.0.0/24";
          ingress = {
            id = gateway;
            port = gatewayPort;
          };
          egress = {
            id = "cccccccccccc";
            # With its source, by which the worker provides it too.
            psk = {inherit (psk) path group;};
            port = 8131;
          };
          kubelets.${pool} = 10250;
          ports = [443];
          webhookURLs."admission.example.test:443" = {
            id = gateway;
            port = 8443;
          };
        };
        net = config.nodes.alpha.system.services.api.idr.kubernetes-api-network;
      in {
        name = "kubernetes-api-network-${
          if physical
          then "physical"
          else "mesh"
        }";
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        defaults = {
          imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
          environment.systemPackages = with pkgs; [curl openssl kubectl iproute2 tcpdump util-linux python3];
          virtualisation = {
            memorySize = lib.mkForce 5120;
            cores = lib.mkForce 4;
            diskSize = 8192;
            qemu.options = ["-cpu host"];
          };
        };
        nodes.alpha = {config, ...}: {
          imports = [self.modules.nixos.kubernetes-control-plane];
          environment.etc = {
            crds.source = self.packages.${system}.cilium.crds;
            admin.source = top.idr-lib.kubernetes.kubeconfigFile pkgs (client "admin");
            "drain.json" = lib.mkIf (!physical) {
              text = builtins.toJSON {
                apiVersion = "v1";
                kind = "List";
                items = config.system.services.maintenance.idr.kubernetes-drain-controller.resources;
              };
            };
          };
          system.services = {
            forwarder = {
              idr.mesh = {
                id = gateway;
                peers.${apiID} = {
                  inherit psk;
                  inbound = ports 8443;
                };
                peers.${pool} = {
                  inherit psk;
                  inbound = ports gatewayPort;
                };
              };
              idr.network.links.api.proxies.api = {
                listen = "[::]:${toString gatewayPort}";
                target = "127.0.0.1:6443";
              };
            };
            api = {
              imports = [self.modules.service.kube-apiserver self.modules.service.kubernetes-api-network];
              idr.kubernetes-api-network = network // lib.optionalAttrs physical {ingressConnections = limit;};
              idr.mesh = {
                id = apiID;
                peers.${gateway} = {inherit psk;};
                peers.${pool} = {
                  inherit psk;
                  inbound = ports 6443 // lib.optionalAttrs (!physical) (ports drainPort);
                };
              };
              systemd.service.unitConfig.ConditionPathExists = "${pki}/api.key";
              idr.kube-apiserver = {
                inherit advertiseAddress serviceClusterIPRange;
                bindAddress = "::";
                serving = leaf "api";
                clientCAFile = caFile;
                etcd.servers = ["http://127.0.0.1:2379"];
                serviceAccount = {
                  issuers = ["https://kubernetes.default.svc"];
                  audiences = ["https://kubernetes.default.svc"];
                  signingKey = secret "sa.key";
                  keyFiles = ["${pki}/sa.pub"];
                };
                kubelet = {
                  inherit caFile;
                  client = leaf "caller";
                };
                flags = {
                  requestheader-client-ca-file = "${pki}/front-ca.crt";
                  requestheader-allowed-names = "front";
                  requestheader-username-headers = "X-Remote-User";
                  requestheader-group-headers = "X-Remote-Group";
                  requestheader-extra-headers-prefix = "X-Remote-Extra-";
                  proxy-client-cert-file = (meshFixture.secret "psk") // (secret "front.crt");
                  proxy-client-key-file = (meshFixture.secret "psk") // (secret "front.key");
                };
              };
            };
            store = {
              idr.network.join = "api";
              process.argv = ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/test"];
              systemd.service.serviceConfig = {
                Type = "notify";
                User = "root";
              };
            };
            maintenance = lib.mkIf (!physical) {
              imports = [self.modules.service.kubernetes-drain-controller];
              idr.network.join = "api";
              systemd.service = {
                wantedBy = lib.mkForce [];
                serviceConfig.WorkingDirectory = "${pki}/bindings";
              };
              idr.kubernetes-drain-controller = {
                api = client "maintenance" // {tlsServerName = "${apiID}.mesh";};
                username = "maintenance";
                serving = leaf "drain";
                port = drainPort;
                bindingCommand = ["${pkgs.coreutils}/bin/cat"];
              };
            };
            manager = {
              imports = [self.modules.service.kube-controller-manager];
              idr.network.join = "api";
              systemd.service.wantedBy = lib.mkForce [];
              idr.kube-controller-manager = {
                api = client "manager";
                flags = {
                  allocate-node-cidrs = true;
                  cluster-cidr = lib.concatStringsSep "," podCIDRs;
                  service-cluster-ip-range = serviceClusterIPRange;
                  node-cidr-mask-size-ipv6 = lib.mkIf (!physical) 112;
                };
              };
            };
          };
        };
        nodes.beta = {
          imports = with self.modules.nixos; [containerd containerd-images kubelet cilium kubernetes-node kubernetes-drain];
          environment.systemPackages = lib.optional physical pkgs.python3;
          boot.kernelModules = ["overlay" "br_netfilter"];
          boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = lib.mkIf physical 0;
          idr.systemd.preset.enable = lib.mkIf physical true;
          idr.network.physical = {
            enable = physical;
            extraInputRules = lib.mkIf physical net.physicalInputRules;
          };
          system.services.worker = {
            imports = [self.modules.service.kubernetes-node net.worker net.gateway];
            idr.mesh = {
              id = pool;
              instanceName = "east";
              peers.${gateway} = {inherit psk;};
              peers.${apiID} = {
                inherit psk;
                inbound = ports 10250;
              };
            };
            idr.kubernetes-drain =
              if physical
              then {rolling.enable = false;}
              else {
                controller = {
                  host = "${apiID}.mesh";
                  port = drainPort;
                  inherit caFile;
                };
                enrollment = {
                  bindingFile = "${pki}/binding";
                  signDrain = [
                    (lib.getExe self.packages.${system}.idr-kubernetes-enrollment)
                    "sign"
                    (toString (pkgs.writeText "signer.json" (builtins.toJSON {
                      cluster = "test";
                      state = "/run/worker-keys";
                    })))
                  ];
                };
              };
            idr.kubernetes-node = {
              api = {
                inherit caFile;
                server =
                  if physical
                  then "https://${gateway}.mesh/"
                  else "https://${apiID}.mesh:6443";
              };
              clientCAFile = caFile;
              transport =
                if physical
                then {physical.interface = "eth1";}
                else {mesh.ipv4 = "172.22.0.2";};
              serviceProbe = ["${pkgs.curl}/bin/curl" "--cacert" caFile "https://10.96.0.1/version"];
            };
            services = {
              containerd.idr.containerd.images."k8s.io"."local.test/extension:v1" = image;
              kubelet.idr.kubelet.credentials = {
                mode = "preissued";
                api.client = leaf "worker";
                serving = leaf "serving";
              };
              cilium.idr.cilium = {
                api.client = leaf "agent";
                settings.install-iptables-rules = lib.mkIf physical true;
              };
            };
          };
          # Naming the mode explicitly changes the datapath's identity while
          # keeping both generations on the same type of Pod interface.
          specialisation.replace = lib.mkIf (!physical) {
            configuration.system.services.worker.services.cilium = {
              idr.cilium.settings.datapath-mode = "veth";
              systemd.service.unitConfig.ConditionPathExists = "!/run/hold-agent";
            };
          };
        };
        testScript = {nodes, ...}: let
          metrics = node: source: name: {
            inherit (nodes.${node}.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.${source}.metrics.${name}) address path;
          };
        in
          ''
            physical = ${
              if physical
              then "True"
              else "False"
            }
            limit = ${toString limit}
            endpoints = ${builtins.toJSON {
              selector = metrics "alpha" "api-selector" "envoy";
              ingress = metrics "beta" "worker-ingress" "envoy";
              callbacks = metrics "beta" "worker-callbacks" "envoy";
              agent = metrics "beta" "worker-cilium" "agent";
            }}
          ''
          + builtins.readFile ./connectivity.py;
      });
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.kubernetes-api-network-mesh = check false;
      checks.kubernetes-api-network-physical = check true;
    };
}
