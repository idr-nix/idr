top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (top) self;
    pki = "/var/lib/fixture";
    ip = "10.203.0.1";
    hosts = {
      east = "10.204.0.2";
      west = "10.204.0.3";
    };
    inner = "10.204.0.4";
    podSubnets = {
      east = "10.61.1.0/24";
      west = "10.61.2.0/24";
    };
    fsid = "5b1f0f2c-6c3e-4c0a-9a57-3f0c7d1e2a44";
    file = name: {
      path = "${pki}/${name}";
      group = "fixture";
      restartTarget = "fixture.target";
      reloadTarget = "fixture.target";
    };
    leaf = name: {
      cert = file "${name}.crt";
      certKey = file "${name}.key";
    };
    api = {
      server = "https://${ip}:443";
      caFile = "${pki}/ca.crt";
    };
    client = current: name: {
      inherit name current;
      # With their sources, by which other machines provide them too.
      keys = lib.genAttrs ["a" "b" "c"] (slot: {inherit (file "${name}-${slot}") path group;});
    };
    declare = import ./fixtures/declaration.nix {inherit top lib pkgs;};
    settings = current: driver: provisioner: params: {
      maintenance = true;
      selectWorkers = true;
      client = client current driver;
      values = {
        provisioner = provisioner // {replicaCount = 2;};
        csiConfig = [
          {
            clusterID = fsid;
            monitors = ["${ip}:6789"];
          }
        ];
        storageClass =
          {
            create = true;
            name = driver;
            clusterID = fsid;
          }
          // params;
      };
    };
    bootstrap = current:
      declare {
        # RBD keeps the default, a provisioner on the Pod network.
        rbd = settings current "rbd" {} {pool = "rbd";};
        cephfs =
          settings current "cephfs" {enableHostNetwork = true;} {
            controllerExpandSecret = "expand";
            fsName = "shared";
            pool = "data";
          }
          // {clients.expand = client current "expand";};
      };
    inherit ((bootstrap "a").kubernetes-ceph-csi.drivers) rbd cephfs;
    # A client with a generated secret, by the public metadata of one rotation.
    rotatedOwner = declare {
      rbd.client = {
        name = "rbd";
        key = {
          sopsFile = ./fixtures/rotated.enc.json;
          key = "key";
          generate.random = {};
        };
      };
    };
    rotated = rotatedOwner.kubernetes-ceph-csi.drivers.rbd;
    # The field of the SOPS file behind a derived key.
    field = key: let
      source = key.secrets.KEY;
    in
      if source ? previousOf
      then "previous ${source.previousOf.key}"
      else source.key;
    published = (lib.head (rotated.state pkgs).namespaces.csi-rbd-keys.resources).stringData;
    # The publisher of each client.
    publish = current: let
      chosen = (bootstrap current).kubernetes-ceph-csi.drivers;
    in
      top.idr-lib.kubernetesState pkgs {
        imports = [(chosen.rbd.state pkgs) (chosen.cephfs.state pkgs)];
        name = "storage";
        publisher = "publisher";
        api = api // {client = leaf "publisher";};
        namespaces =
          lib.genAttrs ["csi-rbd-keys" "csi-cephfs-keys"] (_: {writers = ["admin" "system:kube-controller-manager"];})
          // {apps.writers = ["admin"];};
      };
    state = publish "a";
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    node = name: "${name}.222222222222.mesh";
    worker = name: addr: {config, ...}: let
      rt = config.services.containerd.idr.containerd;
      placement = {
        idr.network.join = name;
        idr.slice = {
          enable = true;
          inherit (config.idr.slice) name;
        };
      };
    in {
      imports = [
        rbd.worker
        cephfs.worker
        # What the drivers give the drain, whose controller the test replaces.
        {
          options.idr.kubernetes-drain = {
            capabilities = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf lib.types.str);
              default = {};
            };
            releaseChecks = lib.mkOption {
              type = lib.types.listOf (lib.types.listOf lib.types.str);
              default = [];
            };
            restageChecks = lib.mkOption {
              type = lib.types.listOf (lib.types.listOf lib.types.str);
              default = [];
            };
          };
        }
      ];
      systemd.service.enable = false;
      idr.slice.enable = true;
      services.containerd = {
        imports = with self.modules.service; [placement containerd containerd-images];
        idr.sharedMounts = lib.mkIf (rt.isolation == null) config.services.kubelet.idr.kubelet.runtimeMounts;
        idr.containerd = {
          cri.enable = true;
          nodeNameFile = "/etc/identity/${name}.json";
          images."k8s.io"."local.test/probe:v1" = image;
          settings.plugins."io.containerd.cri.v1.runtime".cni.conf_dir = "/etc/cni/${name}";
        };
      };
      services.kubelet = {
        imports = [placement self.modules.service.kubelet];
        systemd.service = {
          wantedBy = lib.mkForce [];
          after = [rt.imagesReadyUnit];
          requires = [rt.imagesReadyUnit];
        };
        idr.kubelet = {
          nodeName = node name;
          nodeIPs = [addr];
          credentials = {
            mode = "preissued";
            api = api // {client = leaf name;};
            clientCAFile = api.caFile;
            serving = leaf "${name}-serving";
          };
          settings = {
            containerRuntimeEndpoint = "unix://${rt.paths.socket}";
            inherit (rt) imageServiceEndpoint;
            enableServer = true;
            address = addr;
            nodeStatusUpdateFrequency = "5s";
            systemReserved = {
              memory = "6Gi";
              cpu = "3";
            };
          };
        };
      };
    };
    bin = "${pkgs.kubernetes}/bin";
    control = extra: {serviceConfig.ExecStart = lib.concatStringsSep " " extra;};
    scenario = {
      name,
      script,
      workers ? hosts,
      module,
    }:
      pkgs.testers.runNixOSTest {
        inherit name;
        imports = [self.modules.nixosTest.kvm-clock];
        nodes.machine = {
          config,
          pkgs,
          ...
        }: {
          imports = (with self.modules.nixos; [sops secrets systemd network containerd containerd-images kubelet kubernetes-ceph-csi]) ++ [module];
          virtualisation = {
            memorySize = 11264;
            cores = 6;
            qemu.options = ["-cpu host"];
            diskSize = 16384;
            emptyDiskImages = [4096];
            writableStore = true;
          };
          boot.kernelPackages = pkgs.linuxPackages_latest;
          boot.kernelModules = ["overlay" "br_netfilter"];
          environment.systemPackages = with pkgs; [ceph kubectl openssl util-linux cri-tools iproute2 jq state.command];
          environment.etc =
            {
              "admin".source = top.idr-lib.kubernetes.kubeconfigFile pkgs (api // {client = leaf "admin";});
              "bootstrap".source = state.bootstrap;
              "clients.json".text = builtins.toJSON (lib.mapAttrs (_: c: c.key.path) (
                rbd.cephClients pkgs {} // cephfs.cephClients pkgs {} // cephfs.cephClientsFor pkgs "expand" {}
              ));
              # What the deployments of rotations to clients b and c publish.
              "publish-b".source = lib.getExe (publish "b").command;
              "publish-c".source = lib.getExe (publish "c").command;
              "operator".source = pkgs.symlinkJoin {
                name = "operator";
                paths = lib.unique (map dirOf (lib.concatMap (wave: wave.files) (bootstrap "a").kubernetes-bootstrap.infrastructure));
              };
              "cephx-key".source = pkgs.writers.writeNu "cephx-key" (builtins.readFile ../cephx-key.nu);
              "box".text = "${pkgs.busybox}/bin/busybox";
              # The drivers' worker capabilities, as each worker proves them.
              "capabilities.json".text = builtins.toJSON (lib.mapAttrs (name: _:
                lib.genAttrs (rbd.capabilities ++ cephfs.capabilities) (capability: config.system.services.${name}.idr.kubernetes-drain.capabilities.${capability}))
              workers);
              # The commands that tell each worker's drain which volumes to stage again.
              "restage.json".text = builtins.toJSON (lib.mapAttrs (name: _: config.system.services.${name}.idr.kubernetes-drain.restageChecks) workers);
              "ceph/ceph.conf".text = ''
                [global]
                fsid = ${fsid}
                mon host = ${ip}
                public addr = ${ip}
                osd pool default size = 1
                osd pool default min size = 1
                osd memory target = 939524096
                mon allow pool size one = true
                mon warn on pool no redundancy = false
                auth supported = cephx
              '';
            }
            // lib.mapAttrs' (name: _:
              lib.nameValuePair "identity/${name}.json" {
                text = builtins.toJSON {
                  version = 1;
                  nodeName = node name;
                };
              })
            workers
            // lib.mapAttrs' (name: _:
              lib.nameValuePair "cni/${name}/10-bridge.conflist" {
                text = builtins.toJSON {
                  inherit name;
                  cniVersion = "1.0.0";
                  plugins = [
                    {
                      type = "bridge";
                      bridge = "pods";
                      isDefaultGateway = true;
                      ipam = {
                        type = "host-local";
                        subnet = podSubnets.${name};
                      };
                    }
                  ];
                };
              })
            podSubnets;
          users.groups.fixture = {};
          networking.nftables.enable = true;
          networking.firewall.trustedInterfaces = map (name: "to-${name}") (lib.attrNames podSubnets);
          idr.network.namespaces =
            {
              root = {
                ipv4.address = ip;
                links =
                  lib.mapAttrs (_: _: {
                    ipv4.enable = true;
                    inbound = top.idr-lib.portRules (map (port: {
                        proto = "tcp";
                        inherit port;
                      }) [
                        443
                        3300
                        6789
                        {
                          from = 6800;
                          to = 6900;
                        }
                      ]);
                  })
                  workers;
              };
            }
            // lib.mapAttrs (_: addr: {
              ipv4.address = addr;
              links.root.inbound.kubelet = {
                proto = "tcp";
                port = 10250;
              };
            })
            workers;
          system.services = lib.mapAttrs worker workers;
          systemd.targets.fixture = {};
          systemd.services = {
            store = (control ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/store"]) // {wantedBy = ["multi-user.target"];};
            api = control [
              "${bin}/kube-apiserver"
              "--etcd-servers=http://127.0.0.1:2379"
              "--bind-address=${ip}"
              "--secure-port=443"
              "--advertise-address=${ip}"
              "--service-cluster-ip-range=10.203.0.0/24"
              "--authorization-mode=Node,RBAC"
              "--enable-admission-plugins=NodeRestriction"
              "--allow-privileged=true"
              "--client-ca-file=${pki}/ca.crt"
              "--tls-cert-file=${pki}/api.crt"
              "--tls-private-key-file=${pki}/api.key"
              "--kubelet-preferred-address-types=InternalIP"
              "--kubelet-client-certificate=${pki}/admin.crt"
              "--kubelet-client-key=${pki}/admin.key"
              "--kubelet-certificate-authority=${pki}/ca.crt"
              "--service-account-issuer=https://kubernetes.default.svc"
              "--service-account-key-file=${pki}/sa.key"
              "--service-account-signing-key-file=${pki}/sa.key"
            ];
            manager = control [
              "${bin}/kube-controller-manager"
              "--kubeconfig=/etc/admin"
              "--leader-elect=false"
              "--authentication-kubeconfig=/etc/admin"
              "--authorization-kubeconfig=/etc/admin"
              "--root-ca-file=${pki}/ca.crt"
              "--service-account-private-key-file=${pki}/sa.key"
            ];
            scheduler = control [
              "${bin}/kube-scheduler"
              "--kubeconfig=/etc/admin"
              "--leader-elect=false"
              "--authentication-kubeconfig=/etc/admin"
              "--authorization-kubeconfig=/etc/admin"
            ];
          };
        };
        testScript = builtins.readFile ./cluster.py + builtins.readFile script;
      };
  in {
    # The rotation switched to the client whose key Ceph already had, and
    # keeps the replaced one.
    checks = assert lib.mapAttrs (_: c: field c.key) (rotated.cephClients pkgs {})
    == {
      rbd-a = "previous key";
      rbd-b = "key";
      rbd-c = "key_next";
    }
    && published.userID == "rbd-b"
    && field published.userKey == "key"
    # Ceph and the publisher get derived keys alone. Only the secret that the
    # owner's machine provides says how the key is generated and rotated.
    && map (request: lib.attrNames (request.generate or {})) (lib.concatMap (secret: top.idr-lib.secretGenerationRequests secret.source) rotatedOwner.secrets-used) == [["random"]]; {
      kubernetes-ceph-csi = scenario {
        name = "kubernetes-ceph-csi";
        script = ./volumes.py;
        workers = hosts // {inherit inner;};
        module = import ./isolated {
          inherit self;
          name = "inner";
        };
      };
      # West starts without the option and gets it in a switch.
      kubernetes-raw-rbd = scenario {
        name = "kubernetes-raw-rbd";
        script = ../raw-block/check.py;
        module = {config, ...}: {
          system.services.east.idr.kubernetes-ceph-csi.rawBlock.enable = true;
          specialisation.west.configuration.system.services.west.idr.kubernetes-ceph-csi.rawBlock.enable = true;
          environment.etc = lib.mapAttrs' (name: _:
            lib.nameValuePair "raw-block-${name}.json" {
              text = builtins.toJSON config.system.services.${name}.idr.kubernetes-ceph-csi.rawBlock.capability;
            })
          hosts;
        };
      };
    };
  };
}
