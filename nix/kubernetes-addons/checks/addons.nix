top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    pki = "/var/lib/pki";
    leaf = name: {
      cert.path = "${pki}/${name}.crt";
      certKey.path = "${pki}/${name}.key";
    };
    caFile = "${pki}/ca.crt";
    api = name: {
      server = "https://127.0.0.1:6443";
      inherit caFile;
      client = leaf name;
    };
    kubeconfig = name: top.idr-lib.kubernetes.kubeconfigFile pkgs (api name);
    declare = import ./fixtures/declaration.nix {inherit top lib pkgs;};
    addonsWith = settings:
      declare ({
          agentNamespace = null;
          agentUsers = ["agent"];
        }
        // settings);
    addons = addonsWith {};
    # Both Pods need the worker's user namespace, one under another account.
    patches = {
      Namespace.idr-addons.metadata.labels."pod-security.kubernetes.io/enforce" = "privileged";
      Deployment.cilium-operator.spec = {
        replicas = 1;
        template.spec.hostNetwork = true;
      };
      DaemonSet.node-local-dns.spec.template.spec = {
        hostUsers = true;
        serviceAccountName = "cache";
      };
    };
    overridden = addonsWith {inherit patches;};
    retired = addonsWith {
      inherit patches;
      retireLocalDNS = true;
    };
    eligible = "idr.io.node-restriction.kubernetes.io/user-namespaces";
    # The cluster's isolation policy, with the exceptions the add-ons declare.
    isolation = hostUsers: let
      bundle = import ../../kubernetes-bootstrap/isolation.nix {
        inherit lib;
        cfg = {
          inherit hostUsers;
          enable = true;
          controller = "drain";
          rollout = "immediate";
          customOwners = [];
          daemonSets = [];
          hotplug = [];
          launchers = [];
          rawDevices = [];
          requesters = {};
          statefulSetNamespaces = [];
        };
      };
    in
      pkgs.writeText "isolation.json" (builtins.toJSON {
        apiVersion = "v1";
        kind = "List";
        items = [(lib.recursiveUpdate bundle.params {data.phase = "enforced";})] ++ bundle.resources;
      });
    enrolled = declare {};
    waves = release:
      pkgs.linkFarm "waves" (lib.concatLists (lib.imap1 (i: wave:
        [
          {
            name = "${toString i}/resources.json";
            path = pkgs.writeText "resources.json" (builtins.toJSON {
              apiVersion = "v1";
              kind = "List";
              items = wave.resources;
            });
          }
        ]
        ++ lib.imap1 (j: path: {
          name = "${toString i}/${toString j}.yaml";
          inherit path;
        }) (wave.files or []))
      release.infrastructure));
    application = ip:
      self.lib.kubernetesState pkgs {
        imports = [addons.state];
        name = "blue";
        publisher = "publisher";
        api = api "publisher";
        namespaces.shop = {
          writers = ["admin" "system:kube-scheduler" "system:serviceaccount:kube-system:generic-garbage-collector" "system:serviceaccount:kube-system:root-ca-cert-publisher" "system:serviceaccount:kube-system:service-account-controller"];
          groups = ["system:nodes"];
          resources =
            [
              {
                apiVersion = "v1";
                kind = "Pod";
                metadata.name = "orders";
                spec = {
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 1000;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "orders";
                      image = "local.test/probe:v1";
                      imagePullPolicy = "Never";
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = ["ALL"];
                      };
                    }
                  ];
                };
              }
            ]
            ++ lib.optional (ip != null) {
              apiVersion = "v1";
              kind = "Service";
              metadata.name = "orders";
              spec = {
                clusterIP = ip;
                ports = [{port = 80;}];
              };
            };
        };
      };
    first = application "10.96.0.41";
    nextCache = pkgs.dockerTools.buildImage {
      name = "local.test/cache";
      tag = "next";
      config.Entrypoint = ["${pkgs.coredns}/bin/coredns"];
    };
    nextImage = "${nextCache.imageName}:${nextCache.imageTag}";
    probe = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
      copyToRoot =
        pkgs.writers.writePython3Bin "query-dns" {
          libraries = [pkgs.python3Packages.dnspython];
        } ''
          import asyncio
          import sys
          from pathlib import Path

          import dns.asyncquery
          import dns.exception
          import dns.message
          import dns.resolver

          name, expected, *burst = sys.argv[1:]
          server = dns.resolver.Resolver().nameservers[0]


          async def query(address=server):
              q = dns.message.make_query(name, "A")
              try:
                  reply = await dns.asyncquery.udp(q, address, timeout=1)
              except (dns.exception.DNSException, OSError):
                  return False
              if reply.rcode() != 0 or len(reply.answer) != 1:
                  return False
              return [r.to_text() for r in reply.answer[0]] == [expected]


          async def measure():
              if burst:
                  address, count = burst
                  for _ in range(int(count)):
                      if not await query(address):
                          raise SystemExit("DNS query failed")
                  return

              first = await query()
              Path("/started").touch()
              # A lost packet must not delay the next sample.
              queries = []
              async with asyncio.TaskGroup() as group:
                  while not Path("/stop").exists():
                      queries.append(group.create_task(query()))
                      await asyncio.sleep(0.05)
              results = [first, *(q.result() for q in queries), await query()]
              print(len(results), results.count(False))


          asyncio.run(measure())
        '';
    };
    component = name: args: {
      serviceConfig.ExecStart = lib.concatStringsSep " " (["${pkgs.kubernetes}/bin/kube-${name}"] ++ args);
    };
    controller = name: let
      config = kubeconfig name;
    in [
      "--kubeconfig=${config}"
      "--authentication-kubeconfig=${config}"
      "--authorization-kubeconfig=${config}"
      "--leader-elect=false"
    ];
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.kubernetes-addons = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
        psk = meshFixture.secret "psk";
      in {
        name = "kubernetes-addons";
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        defaults = {
          virtualisation.cores = lib.mkForce 4;
          environment.systemPackages = with pkgs; [openssl kubectl cri-tools];
        };
        nodes.alpha = {
          virtualisation.memorySize = lib.mkForce 4608;
          environment.etc =
            lib.concatMapAttrs (name: release: {
              "${name}/isolation.json".source = isolation (lib.concatMap (wave: wave.hostUsers or []) release.infrastructure);
              "${name}/waves".source = waves release;
            }) {inherit addons overridden;}
            // {
              "retired/waves".source = waves retired;
              "admin".source = kubeconfig "admin";
              "publish".source = lib.getExe first.command;
              "withdraw".source = lib.getExe (application null).command;
              "replace".source = lib.getExe (application "10.96.0.42").command;
              "bootstrap".source = first.bootstrap;
              "enrolled.json".text = builtins.toJSON {
                apiVersion = "v1";
                kind = "List";
                items = enrolled.grants;
              };
            };
          networking.firewall.allowedTCPPorts = [6443];
          system.services.management = {
            idr.mesh = {
              id = "aaaaaaaaaaaa";
              peers.bbbbbbbbbbbb = {
                inherit psk;
                inbound.api = {
                  proto = "tcp";
                  port = 6443;
                };
              };
            };
            idr.network.links.physical.proxies.api = {
              listen = "[::]:6443";
              target = "127.0.0.1:6443";
            };
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          };
          systemd.services = {
            store = {
              wantedBy = ["multi-user.target"];
              serviceConfig = {
                Type = "notify";
                ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/addons-store --listen-client-urls=http://127.0.0.1:12379 --advertise-client-urls=http://127.0.0.1:12379 --listen-peer-urls=http://127.0.0.1:12380";
              };
            };
            api = component "apiserver" [
              "--etcd-servers=http://127.0.0.1:12379"
              "--advertise-address=192.168.1.1"
              "--service-cluster-ip-range=10.96.0.0/16"
              "--authorization-mode=Node,RBAC"
              "--enable-admission-plugins=NodeRestriction"
              "--client-ca-file=${caFile}"
              "--tls-cert-file=${pki}/api.crt"
              "--tls-private-key-file=${pki}/api.key"
              "--service-account-issuer=https://kubernetes.default.svc"
              "--service-account-signing-key-file=${pki}/sa.key"
              "--service-account-key-file=${pki}/sa.key"
            ];
            manager = component "controller-manager" (controller "manager"
              ++ [
                "--use-service-account-credentials=true"
                "--service-account-private-key-file=${pki}/sa.key"
                "--root-ca-file=${caFile}"
                "--allocate-node-cidrs=true"
                "--cluster-cidr=10.61.0.0/16"
                "--service-cluster-ip-range=10.96.0.0/16"
              ]);
            scheduler = component "scheduler" (controller "scheduler");
          };
        };
        nodes.beta = {
          imports = with self.modules.nixos; [containerd containerd-images kubelet cilium kubernetes-node kubernetes-drain];
          specialisation.next.configuration.system.services.pool.services.containerd.idr.containerd.images."k8s.io".${nextImage} = nextCache;
          virtualisation = {
            memorySize = lib.mkForce 6144;
            diskSize = 12288;
            qemu.options = ["-cpu host"];
          };
          boot.kernelModules = ["overlay" "br_netfilter"];
          boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 0;
          idr.network.physical = {
            enable = true;
            extraForwardRules = ''
              iifname "lxc*" ip daddr 10.61.0.0/16 accept
              iifname "cilium_*" ip daddr 10.61.0.0/16 accept
              ip saddr 10.61.0.0/16 ip daddr 192.168.1.1 tcp dport 6443 accept
              iifname "eth1" ip saddr 192.168.1.1 tcp sport 6443 ip daddr 10.61.0.0/16 ct state established accept
            '';
          };
          system.services.pool = {
            imports = [self.modules.service.kubernetes-node addons.worker];
            idr.mesh = {
              id = "bbbbbbbbbbbb";
              instanceName = "east";
              peers.aaaaaaaaaaaa = {inherit psk;};
            };
            idr.kubernetes-node = {
              api = {
                inherit caFile;
                server = "https://aaaaaaaaaaaa.mesh:6443";
              };
              clientCAFile = caFile;
              transport.physical.interface = "eth1";
              serviceProbe = ["${pkgs.curl}/bin/curl" "--cacert" caFile "https://10.96.0.1"];
            };
            idr.kubernetes-drain.rolling.enable = false;
            services = {
              containerd.idr.containerd.images."k8s.io"."local.test/probe:v1" = probe;
              kubelet.idr.kubelet.credentials = {
                mode = "preissued";
                api.client = leaf "worker";
                serving = leaf "serving";
              };
              cilium.idr.cilium = {
                api.client = leaf "agent";
                settings = {
                  install-iptables-rules = true;
                  enable-ipv4-masquerade = true;
                };
              };
            };
          };
        };
        testScript = {nodes, ...}:
          ''
            box = "${pkgs.busybox}/bin/busybox"
            next_image = "${nextImage}"
            eligible = "${eligible}=v1"
            ready = "${lib.escapeShellArgs nodes.beta.system.services.pool.idr.kubernetes-node.readyCheck}"
            socket = "${nodes.beta.system.services.pool.services.containerd.idr.containerd.paths.socket}"
          ''
          + builtins.readFile ./addons.py;
      });
    };
}
