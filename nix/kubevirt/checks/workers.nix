# Two workers on one OS run guests with passthrough, local disks and live
# migration. Control plane, bootstrap and Pod isolation are the real ones.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    k = top.idr-lib.kubernetes;
    apiID = "aaaaaaaaaaaa";
    pool = "bbbbbbbbbbbb";
    gateway = "dddddddddddd";
    bootstrap = "999999999999";
    pki = "/run/fixture";
    secret = file: {path = "${pki}/${file}";};
    leaf = name: {
      cert = secret "${name}.crt";
      certKey = secret "${name}.key";
    };
    caFile = "${pki}/ca.crt";
    local = name: {
      inherit caFile;
      server = "https://127.0.0.1:6443";
      client = leaf name;
    };
    tcp = port: {
      proto = "tcp";
      inherit port;
    };
    advertiseAddress = "10.200.0.1";
    serviceClusterIPRange = "10.96.0.0/16,fd44::/112";
    podCIDRs = ["10.61.0.0/16" "fd63::/96"];
    guest = import ./guest {inherit pkgs;};
    # The disks need not survive a crash of the host, so no write waits
    # until they flush.
    disk."/".options = ["nobarrier"];
    hosts = {
      east = {
        ip = "172.22.0.2";
        address = "0000:00:16.0";
        cpus = "2-5";
      };
      west = {
        ip = "172.22.0.3";
        address = "0000:00:17.0";
        cpus = "6-9";
      };
    };
    node = name: "${name}.${pool}.mesh";
    check = name: isolation:
      pkgs.testers.runNixOSTest ({
        meshFixture,
        config,
        ...
      }: let
        psk = meshFixture.secret "psk";
        drain = config.nodes.alpha.system.services.maintenance.idr.kubernetes-drain-controller;
        kv = config.nodes.alpha.system.services.initialize.idr.kubevirt-cluster;
        net = config.nodes.alpha.system.services.api.idr.kubernetes-api-network;
        # Only the rights of the agents. The workers run without the add-ons.
        addons = import ../../kubernetes-addons/checks/fixtures/declaration.nix {inherit top lib pkgs;} {
          agentNamespace = null;
          agentUsers = ["agent"];
        };
        state = top.idr-lib.kubernetesState pkgs {
          imports = [addons.state kv.state];
          name = "test";
          publisher = "publisher";
          bootstrapUser = "bootstrap";
          maintenance = drain.username;
          api = local "publisher";
          namespaces.guests.writers = ["admin"];
        };
        worker = name: {
          ip,
          address,
          ...
        }: {config, ...}: {
          imports = with self.modules.service; [kubernetes-node kubevirt-worker net.worker net.gateway];
          idr.mesh = {
            id = pool;
            instanceName = name;
            firewall.input = ''
              iifname "idr-mesh" ip6 saddr ${top.idr-lib.meshRange config.idr.mesh} udp dport 8472 accept
            '';
            peers = {
              ${gateway} = {inherit psk;};
              ${pool} = {inherit psk;};
              ${apiID} = {
                inherit psk;
                inbound.kubelet = tcp 10250;
              };
            };
          };
          idr.pci.devices.${name} = {
            inherit address;
            driver = "vfio-pci";
            vendorId = "1234";
            deviceId = "11e8";
          };
          idr.kubevirt.filesystemHotplug = isolation.${name} == "host";
          idr.kubernetes-drain = {
            controller = {
              host = "${apiID}.mesh";
              inherit caFile;
              inherit (drain) port;
            };
            enrollment = {
              bindingFile = "/var/lib/${name}-keys/binding.json";
              signDrain = [
                (lib.getExe self.packages.${system}.idr-kubernetes-enrollment)
                "sign"
                (toString (pkgs.writeText "signer.json" (builtins.toJSON {
                  cluster = "test";
                  state = "/var/lib/${name}-keys";
                })))
              ];
            };
            # Stand in for a driver that needs its volume staged again.
            restageChecks = lib.optional (isolation.${name} == "host") [
              (pkgs.writers.writeNu "restage" ''
                if ("/run/restage" | path exists) { print (open --raw /run/restage) }
              '')
            ];
          };
          idr.kubernetes-node = {
            isolation = isolation.${name};
            api = {
              inherit caFile;
              server = "https://${apiID}.mesh:6443";
            };
            clientCAFile = caFile;
            transport.mesh.ipv4 = ip;
            serviceProbe = ["${pkgs.curl}/bin/curl" "--cacert" caFile "https://10.96.0.1/version"];
          };
          services = {
            containerd = {
              idr.containerd.images."k8s.io"."local.test/guest:v1" = self.containerdImages.withRepoDigest guest;
              systemd.service.serviceConfig.LimitMEMLOCK = lib.mkIf (isolation.${name} == "host") "1G";
            };
            kubelet.idr.kubelet = {
              credentials = {
                mode = "preissued";
                api.client = leaf "worker-${name}";
                serving = leaf "serving-${name}";
              };
              settings.nodeStatusUpdateFrequency = "3s";
            };
            cilium = {
              # The first import takes over a minute. Until it finishes,
              # kubelet cannot publish the addresses Cilium checks at startup.
              systemd.service.after = [config.services.containerd.idr.containerd.imagesReadyUnit];
              idr.cilium.api.client = leaf "agent";
            };
          };
        };
      in {
        inherit name;
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        defaults.environment.systemPackages = with pkgs; [openssl kubectl cri-tools iproute2 util-linux];
        nodes.alpha = {
          imports = with self.modules.nixos; [kubernetes-control-plane kubernetes-bootstrap];
          virtualisation = {
            memorySize = lib.mkForce 2560;
            cores = lib.mkForce 4;
            diskSize = 4096;
            fileSystems = disk;
          };
          environment.etc = {
            crds.source = self.packages.${system}.cilium.crds;
            admin.source = k.kubeconfigFile pkgs (local "admin");
          };
          system.services = {
            forwarder = {
              idr.mesh = {
                id = gateway;
                peers.${pool} = {
                  inherit psk;
                  inbound.enrollment = tcp 9443;
                };
              };
              idr.network.links.api.proxies.api = {
                listen = "[::]:9443";
                target = "127.0.0.1:6443";
              };
            };
            api = {
              imports = with self.modules.service; [kube-apiserver kubernetes-api-network];
              idr.kubernetes-api-network = {
                inherit podCIDRs;
                advertisements = "10.200.0.0/24";
                ingress = {
                  id = gateway;
                  port = 9443;
                };
                egress = {
                  id = "cccccccccccc";
                  # With its source, by which the workers provide it too.
                  psk = {inherit (psk) path group;};
                  port = 8131;
                };
                kubelets.${pool} = 10250;
                ports = [443 8186];
              };
              idr.mesh = {
                id = apiID;
                peers = lib.genAttrs [pool bootstrap] (peer: {
                  inherit psk;
                  inbound = {api = tcp 6443;} // lib.optionalAttrs (peer == pool) {maintenance = tcp drain.port;};
                });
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
                  allow-privileged = true;
                  requestheader-client-ca-file = "${pki}/front-ca.crt";
                  requestheader-allowed-names = "front";
                  requestheader-username-headers = "X-Remote-User";
                  requestheader-group-headers = "X-Remote-Group";
                  requestheader-extra-headers-prefix = "X-Remote-Extra-";
                  proxy-client-cert-file = meshFixture.secret "psk" // secret "front.crt";
                  proxy-client-key-file = meshFixture.secret "psk" // secret "front.key";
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
            manager = {
              imports = [self.modules.service.kube-controller-manager];
              idr.network.join = "api";
              systemd.service.wantedBy = lib.mkForce [];
              idr.kube-controller-manager = {
                api = local "manager";
                flags = {
                  allocate-node-cidrs = true;
                  cluster-cidr = lib.concatStringsSep "," podCIDRs;
                  service-cluster-ip-range = serviceClusterIPRange;
                  node-cidr-mask-size-ipv6 = 112;
                };
              };
            };
            scheduler = {
              imports = [self.modules.service.kube-scheduler];
              idr.network.join = "api";
              systemd.service.wantedBy = lib.mkForce [];
              idr.kube-scheduler.api = local "scheduler";
            };
            maintenance = {
              imports = [self.modules.service.kubernetes-drain-controller];
              idr.network.join = "api";
              systemd.service.wantedBy = lib.mkForce [];
              idr.kubernetes-drain-controller = {
                api = local "maintenance";
                username = "test:drain";
                port = 9444;
                serving = leaf "maintenance-server";
                bindingCommand = [(pkgs.writers.writeNu "binding" ''def main [node: string] { print (open --raw $"${pki}/($node)") }'')];
                inherit (kv) managedInfrastructure capabilities;
                kubevirtNamespaces = lib.attrNames kv.state.namespaces;
                # A volume drain reads the claim. The local disk itself
                # has no approved storage class and must stay on east.
                storageClasses.portable = "fixture.csi.test";
              };
            };
            initialize = {
              imports = with self.modules.service; [kubernetes-bootstrap kubevirt-cluster];
              idr.mesh = {
                id = bootstrap;
                peers.${apiID} = {inherit psk;};
              };
              idr.kubevirt-cluster = {
                guests.guests.hotplug = true;
                spec = {
                  workloads.nodePlacement.tolerations = [
                    {
                      key = "test.idr/virtualization";
                      operator = "Exists";
                      effect = "NoSchedule";
                    }
                  ];
                  infra = {
                    replicas = 1;
                    nodePlacement.nodeSelector."kubernetes.io/hostname" = node "west";
                  };
                  configuration = {
                    developerConfiguration.featureGates = ["HostDevices" "DeclarativeHotplugVolumes"];
                    permittedHostDevices.pciHostDevices = [
                      {
                        pciVendorSelector = "1234:11e8";
                        resourceName = "test.idr/edu";
                      }
                    ];
                  };
                };
              };
              idr.kubernetes-bootstrap = {
                cluster = "test";
                api = {
                  inherit caFile;
                  server = "https://${apiID}.mesh:6443";
                  client = leaf "bootstrap";
                };
                states.test.bundle = state.bootstrap;
                isolation = drain.isolation // {wait = "prepared";};
                grants = drain.resources;
                inherit (drain) infrastructure;
                timeout = 480;
              };
            };
          };
        };
        nodes.beta = {
          imports = with self.modules.nixos; [containerd containerd-images kubelet cilium kubernetes-node kubernetes-drain kubevirt pci];
          virtualisation = {
            memorySize = lib.mkForce 12288;
            cores = lib.mkForce 10;
            diskSize = 24576;
            fileSystems = disk;
            qemu.options = [
              "-cpu host"
              "-machine q35,kernel-irqchip=split"
              "-device intel-iommu,intremap=on"
              "-device edu,addr=16.0"
              "-device edu,addr=17.0"
            ];
          };
          boot.kernelModules = ["kvm_amd" "kvm_intel" "overlay" "br_netfilter"];
          environment.systemPackages = [pkgs.pciutils];
          environment.etc."handler.json".text = builtins.toJSON kv.managedInfrastructure."kubevirt/virt-handler";
          system.services = lib.mapAttrs worker hosts;
          systemd.slices = lib.mapAttrs' (name: {cpus, ...}:
            lib.nameValuePair "system-${name}" {
              sliceConfig = {
                MemoryMax = "5G";
                AllowedCPUs = cpus;
              };
            })
          hosts;
        };
        testScript =
          ''
            isolation = ${builtins.toJSON isolation}
          ''
          + builtins.readFile ./workers.py;
      });
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.kubevirt = check "kubevirt" {
        east = "userNamespace";
        west = "userNamespace";
      };
      # A worker in each mode shares the kernel, as during an upgrade.
      checks.kubevirt-host = check "kubevirt-host" {
        east = "host";
        west = "userNamespace";
      };
    };
}
