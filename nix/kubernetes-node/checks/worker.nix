top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    apiID = "aaaaaaaaaaaa";
    pool = "bbbbbbbbbbbb";
    ipv4Pool = "172.22.0.0/29";
    registrarID = "eeeeeeeeeeee";
    k = top.idr-lib.kubernetes;
    bin = "${pkgs.kubernetes}/bin";
    box = "${pkgs.busybox}/bin/busybox";
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = [box "sleep" "86400"];
    };
    # Images in the machine's store, the second and third served by a cache.
    payload = color: pkgs.writeTextDir "share/color" color;
    stored = color:
      self.containerdImages.buildImage pkgs {
        config.Entrypoint = [box "sleep" "86400"];
        copyToRoot =
          [(payload color)]
          ++ lib.optionals (color == "shared") [
            (pkgs.writeTextDir "etc/passwd" "root:x:0:0::/:/bin/sh\n")
            (pkgs.writeTextDir "etc/group" "extra:x:1234:root\n")
          ];
      };
    shared = stored "shared";
    remote = stored "remote";
    unsigned = stored "unsigned";
    signingKey = "image-test-1:1/icU6Hlts+rG2LxnM8NoIMcrLWAzdCgJEOLjewE8DxGQKUPC9+LF07Ci6sEjhQP2G50TfF9TkQFBwwVRW5FXw==";
    # The kubelet's minor version less one, which the API servers emulate.
    older = toString (lib.toInt (lib.versions.minor pkgs.kubernetes.version) - 1);
    check = variant:
      pkgs.testers.runNixOSTest ({meshFixture, ...}: let
        physical = variant == "physical";
        upgrade = variant == "upgrade";
        rotating = variant == "authorities";
        control = import ./fixtures/authorities.nix {inherit top lib apiID pool registrarID psk leaf endpoint;};
        psk = meshFixture.secret "psk";
        endpoint = {
          server = "https://${apiID}.mesh:6443";
          caFile = "/var/lib/pki/ca.crt";
        };
        leaf = name: {
          cert.path = "/var/lib/pki/${name}.crt";
          certKey.path = "/var/lib/pki/${name}.key";
        };
        budget = maxPods:
          pkgs.writeTextDir "budget/worker.conf" (builtins.toJSON {
            apiVersion = "kubelet.config.k8s.io/v1beta1";
            kind = "KubeletConfiguration";
            inherit maxPods;
          });
        worker = label: let
          sharedStore = physical && label == "east";
        in {
          imports = with self.modules.nixos; [containerd containerd-images kubelet cilium kubernetes-node kubernetes-drain];
          virtualisation = {
            memorySize = lib.mkForce 6144;
            cores = lib.mkForce 4;
            diskSize = 12288;
            qemu.options = ["-cpu host"];
            vlans = lib.mkIf (!physical) [];
            writableStore = lib.mkIf sharedStore false;
          };
          # Linux cannot map the IDs of the overlay that makes a test VM's store
          # writable. This worker has its store on the disk, like a real machine.
          systemd.services.disk-store = lib.mkIf sharedStore {
            unitConfig.DefaultDependencies = false;
            wantedBy = ["sysinit.target"];
            after = ["local-fs.target"];
            before = ["register-nix-paths.service" "sysinit.target" "shutdown.target"];
            conflicts = ["shutdown.target"];
            restartIfChanged = false;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = pkgs.writers.writeNu "disk-store" ''
                let registration = open --raw /proc/cmdline | parse --regex 'regInfo=(?<file>\S+)' | get 0.file
                mkdir /nix/.disk-store
                # In the build sandbox the shared store can belong to nobody. The
                # worker's view maps only root, which owns a real store.
                cd /nix/.ro-store
                open --raw ($registration | path dirname | path join store-paths) | lines | path basename | chunks 64
                  | par-each --threads 4 {|paths| ^${pkgs.coreutils}/bin/cp --archive --no-preserve=ownership --target-directory=/nix/.disk-store ...$paths }
                  | ignore
                ^${pkgs.util-linux}/bin/mount --bind --options ro,nosuid,nodev /nix/.disk-store /nix/store
              '';
            };
          };
          # The driver attaches a fresh NIC to each copy of this one VM.
          networking.useNetworkd = lib.mkIf (!physical) true;
          systemd.network.networks."10-worker" = lib.mkIf (!physical) {
            matchConfig.Name = "eth1";
            networkConfig = {
              DHCP = "ipv4";
              IPv6AcceptRA = true;
            };
            dhcpV4Config.ClientIdentifier = "mac";
          };
          idr.mesh.publicAddresses = lib.mkIf (!physical) (lib.mkForce []);
          # As the base preset mounts it.
          boot.specialFileSystems."/proc".options = ["hidepid=2"];
          boot.kernelModules = ["overlay" "br_netfilter"];
          boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = lib.mkIf physical 0;
          idr.network.physical = {
            enable = physical;
            extraInputRules = lib.optionalString physical ''
              iifname "eth1" ip saddr 192.168.1.0/24 udp dport 8472 accept
            '';
            extraForwardRules = lib.optionalString physical ''
              iifname "lxc*" ip daddr 10.61.0.0/16 accept
              iifname "cilium_*" ip daddr 10.61.0.0/16 accept
            '';
          };
          system.services.worker = {config, ...}: {
            imports = with self.modules.service;
              [kubernetes-node]
              ++ lib.optionals (!physical) [
                kubernetes-enrollment
                {
                  idr.kubernetes-enrollment = {
                    cluster = "test";
                    registrar = endpoint // {server = "https://${registrarID}.mesh:9443";};
                  };
                }
              ];
            idr.mesh = {
              id = pool;
              firewall.input = lib.mkIf (!physical) ''
                iifname "idr-mesh" ip6 saddr ${top.idr-lib.meshRange config.idr.mesh} udp dport 8472 ct state untracked counter
              '';
              instanceName =
                if physical
                then label
                else {generate = true;};
              peers = {
                ${apiID} = {
                  inherit psk;
                  inbound.kubelet = {
                    proto = "tcp";
                    port = 10250;
                  };
                };
                ${pool} = lib.mkIf (!physical) {inherit psk;};
                ${registrarID} = lib.mkIf (!physical) {inherit psk;};
              };
            };
            idr.kubernetes-node = {
              api = endpoint;
              clientCAFile = endpoint.caFile;
              issuers = lib.mkIf (!physical) {
                client = "/var/lib/pki/client-ca.crt";
                serving = "/var/lib/pki/serving-ca.crt";
              };
              # The physical cluster mixes both modes; west runs as host root.
              isolation = lib.mkIf (label == "west") "host";
              # Fewer than the 110 Pods that kubelet allows without the budget.
              podSlots = lib.mkIf (!physical) 64;
              binds = [
                {
                  source = pkgs.writeText "bound-file" "bound";
                  target = "/etc/worker-bound/file";
                  readOnly = true;
                }
              ];
              probeOnJoin = !physical;
              transport =
                if physical
                then {physical.interface = "eth1";}
                else {mesh.pools = [pool];};
              serviceProbe = [
                (pkgs.writers.writeNu "probe-worker-service" ''
                  let result = ^${pkgs.curl}/bin/curl --max-time 3 -fsS http://10.96.0.42 | complete
                  if $result.exit_code in [7 28] { exit 75 }
                  exit $result.exit_code
                '')
              ];
            };
            idr.kubernetes-drain =
              if physical
              then {
                # Exercise the blocked switch on a preissued worker with no authority.
                rolling.enable = false;
              }
              else {
                rolling.bundle = budget 23;
                controller = {
                  host = "${registrarID}.mesh";
                  port = 9444;
                  inherit (endpoint) caFile;
                };
              };
            services = {
              containerd.idr.containerd.images."k8s.io"."local.test/probe:v1" = image;
              # Shared-store images in a worker with a user namespace, whose
              # snapshotter reaches the machine's Nix daemon as an untrusted
              # client. Other images keep overlayfs.
              containerd.idr.containerd.nixSnapshotter = lib.mkIf sharedStore {
                enable = true;
                images."k8s.io"."local.test/store:shared" = shared;
                cache = {
                  url = "http://127.0.0.1:5001";
                  publicKeys = ["image-test-1:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8="];
                };
              };
              containerd.idr.containerd.settings.plugins = lib.mkIf sharedStore {
                "io.containerd.cri.v1.images".snapshotter = "overlayfs";
                "io.containerd.cri.v1.runtime".containerd.runtimes.nix = {
                  runtime_type = "io.containerd.runc.v2";
                  snapshotter = "nix";
                };
              };
              # Check the host view before the launcher joins the worker.
              kubelet.systemd.service.serviceConfig.ExecStartPre = lib.mkIf upgrade [
                "${pkgs.coreutils}/bin/test ! -w /sys/fs/cgroup/cgroup.procs"
                "${pkgs.coreutils}/bin/test -w /sys/fs/cgroup/cgroup.subtree_control"
              ];
              # Between setpriv and the selected kubelet, try operations that
              # the launcher needs. Run harmless commands if a check fails.
              kubelet.process.argv = lib.mkIf upgrade (lib.mkAfter [
                (pkgs.writers.writeNu "check-kubelet-privileges" ''
                  def --wrapped main [...command: string] {
                    let noop = "${pkgs.coreutils}/bin/true"
                    let checks = [
                      (^${pkgs.util-linux}/bin/unshare --mount --propagation unchanged $noop | complete)
                      (^${pkgs.util-linux}/bin/nsenter --uts=/proc/self/ns/uts $noop | complete)
                      (^${pkgs.util-linux}/bin/setpriv --reuid=0 --regid=0 --keep-groups $noop | complete)
                    ]
                    for result in $checks {
                      if $result.exit_code == 0 or ($result.stderr !~ 'Operation not permitted') {
                        error make {msg: $"Expected kubelet setup call to be denied: ($result)"}
                      }
                    }
                    exec ($command | first) ...($command | skip 1)
                  }
                '')
              ]);
              kubelet.idr.kubelet = {
                settings.nodeStatusUpdateFrequency = "5s";
                settings.systemReserved.memory = lib.mkIf physical "2Gi";
                settings.registerWithTaints = lib.mkIf (!physical) [
                  {
                    key = "test.idr/pool";
                    effect = "PreferNoSchedule";
                    value = "blue";
                  }
                ];
                credentials = lib.mkIf physical {
                  mode = "preissued";
                  api.client = leaf "worker";
                  serving = leaf "serving";
                };
              };
              cilium.idr.cilium.api.client = lib.mkIf physical (leaf "agent");
              cilium.idr.cilium.settings.install-iptables-rules = lib.mkIf physical true;
            };
          };
          systemd.slices.system-worker.sliceConfig.MemoryMax = lib.mkIf physical "5G";
          # A stopped container still owns the first slot of the default pool.
          containers.reserved = lib.mkIf physical {
            path = "/nix/var/nix/profiles/per-container/reserved";
            privateUsers = 524288;
          };
          specialisation.changed = lib.mkIf physical {
            configuration.systemd.slices.system-worker.sliceConfig.MemoryMax = lib.mkForce "4G";
          };
          specialisation.graceful = lib.mkIf (physical && label == "east") {
            configuration.security.polkit.enable = true;
          };
          specialisation.overlap = lib.mkIf physical {
            configuration.containers.reserved.privateUsers = lib.mkForce 1114112;
            configuration.users.groups.archive.gid = 1179648;
            # As a service Nix daemon added later, whose range comes from its name.
            configuration.users.users.builds = {
              isSystemUser = true;
              group = "nogroup";
              subUidRanges = [
                {
                  startUid = 1048576;
                  count = 65536;
                }
              ];
            };
          };
          specialisation.crowded = lib.mkIf physical {
            configuration = {
              # As many IDs as the worker already reserves.
              idr.kubernetes-node.ids.ranges = [
                {
                  first = 524288 + 65536;
                  count = 1025 * 65536;
                }
              ];
              system.services.worker.idr.kubernetes-node.podSlots = 1025;
            };
          };
          specialisation.previous = lib.mkIf upgrade {
            configuration.system.services.worker = {
              idr.kubernetes-drain.rolling.bundle = lib.mkForce (budget 29);
              # An update changes the programs of these units too.
              services.cilium.systemd.services = lib.genAttrs ["datapath" "broker"] (_: {environment.CHANGED = "1";});
              # The same program, as the previous minor version of Kubernetes.
              services.kubelet.idr.kubelet.package = pkgs.kubernetes // {version = "${lib.versions.major pkgs.kubernetes.version}.${older}.0";};
            };
          };
          specialisation.host = lib.mkIf (variant == "mesh") {
            configuration.system.services.worker = {
              idr.kubernetes-node.isolation = lib.mkForce "host";
              idr.kubernetes-drain.rolling.bundle = lib.mkForce (budget 29);
            };
          };
          # A routine change that restarts kubelet without a drain.
          specialisation.routine = lib.mkIf (variant == "mesh") {
            configuration.system.services.worker.services.kubelet.idr.kubelet.settings.nodeStatusUpdateFrequency = lib.mkForce "6s";
          };
          # Unrooted closures for the cache.
          virtualisation.additionalPaths = lib.mkIf physical [remote unsigned];
          nix.settings.experimental-features = lib.mkIf physical ["nix-command"];
        };
      in {
        name = "kubernetes-node-${variant}";
        imports = [
          (lib.modules.importApply ../../mesh/checks/fixture.nix {
            inherit top;
            gamma = physical || rotating;
          })
        ];
        defaults.environment.systemPackages = with pkgs; [openssl kubectl util-linux cri-tools iproute2 tcpdump];
        nodes =
          lib.optionalAttrs physical {gamma = worker "west";}
          // lib.optionalAttrs rotating {gamma = control 2;}
          // {
            beta = worker "east";
            alpha = {config, ...}: let
              registrar = config.system.services.registrar.idr.kubernetes-registrar;
              reader = config.system.services.maintenance.idr.kubernetes-enrollment-reader;
              authority = config.system.services.maintenance.idr.kubernetes-drain-controller;
              localAPI = name:
                endpoint
                // {
                  server = "https://127.0.0.1:6443";
                  client = leaf name;
                };
              operator = endpoint // {client = leaf "maintenance";};
              manual.systemd.service.wantedBy = lib.mkForce [];
              bundle = resources:
                builtins.toJSON {
                  apiVersion = "v1";
                  kind = "List";
                  items = resources;
                };
            in {
              imports = lib.optional rotating (control 1);
              virtualisation = {
                memorySize = lib.mkIf (!rotating) (lib.mkForce 4096);
                cores = lib.mkForce 4;
              };
              environment.etc = {
                "crds".source = self.packages.${system}.cilium.crds;
                "admin".source = k.kubeconfigFile pkgs (localAPI "admin");
                "enrollment" = lib.mkIf (!physical) {
                  source = "${registrar.bootstrap}/enrollment";
                };
                "bootstrap.json" = lib.mkIf (!physical) {
                  text = bundle (
                    reader.resources
                    ++ authority.resources
                    ++ k.servingApproverResources {
                      inherit (registrar) enrollment;
                      users = ["approver"];
                    }
                  );
                };
              };
              networking.interfaces.eth1.ipv6.addresses = lib.mkIf (!physical) [
                {
                  address = "2001:1000:42::1";
                  prefixLength = 64;
                }
              ];
              networking.firewall.allowedUDPPorts = lib.mkIf (!physical) [67];
              specialisation.emulate = lib.mkIf (!physical && !rotating) {
                configuration.system.services.api.process.argv = ["--emulated-version=${lib.versions.major pkgs.kubernetes.version}.${older}"];
              };
              services.dnsmasq = lib.mkIf (!physical) {
                enable = true;
                settings = {
                  interface = "eth1";
                  port = 0;
                  enable-ra = true;
                  dhcp-range = ["192.168.1.10,192.168.1.29,1h" "2001:1000:42::,ra-only,64,1h"];
                };
              };
              system.services.registrar = lib.mkIf (!physical) {
                imports = [self.modules.service.kubernetes-registrar manual];
                idr.mesh = {
                  id = registrarID;
                  peers.${apiID} = {inherit psk;};
                  peers.${pool} = {
                    inherit psk;
                    inbound = top.idr-lib.portRules (map (port: {
                      proto = "tcp";
                      inherit port;
                    }) [9443 9444]);
                  };
                };
                idr.kubernetes-registrar = {
                  cluster = "test";
                  api = endpoint // {client = leaf "registrar";};
                  username = "registrar";
                  serving = leaf "registrar-server";
                  workers.${pool} = "mesh";
                  inherit ipv4Pool;
                  agentRole = "cilium";
                };
              };
              system.services.maintenance = lib.mkIf (!physical) {
                imports = with self.modules.service; [kubernetes-drain-controller kubernetes-enrollment-reader manual];
                idr.network.join = "registrar";
                idr.kubernetes-drain-controller = {
                  api = operator;
                  username = "maintenance";
                  port = 9444;
                  serving = leaf "maintenance-server";
                  inherit (reader) bindingCommand;
                };
                idr.kubernetes-enrollment-reader = {
                  api = operator;
                  username = "maintenance";
                  cluster = "test";
                };
              };
              system.services.approver = lib.mkIf (!physical) {
                imports = [self.modules.service.kubelet-serving-approver manual];
                idr.network.join = "api";
                idr.kubelet-serving-approver = {
                  api = localAPI "approver";
                  inherit (registrar) enrollment;
                };
              };
              system.services.signer = lib.mkIf (!physical && !rotating) {
                imports = [manual];
                idr.network.join = "api";
                systemd.service.serviceConfig.User = "root";
                process.argv = [
                  "${bin}/kube-controller-manager"
                  "--kubeconfig=${k.kubeconfigFile pkgs (localAPI "signer")}"
                  "--leader-elect=false"
                  "--use-service-account-credentials=true"
                  "--root-ca-file=/var/lib/pki/ca.crt"
                  "--controllers=csrsigning"
                  "--cluster-signing-kubelet-client-cert-file=/var/lib/pki/client-ca.crt"
                  "--cluster-signing-kubelet-client-key-file=/var/lib/pki/client-ca.key"
                  "--cluster-signing-kubelet-serving-cert-file=/var/lib/pki/serving-ca.crt"
                  "--cluster-signing-kubelet-serving-key-file=/var/lib/pki/serving-ca.key"
                ];
              };
              system.services.api = lib.mkIf (!rotating) {
                idr.mesh = {
                  id = apiID;
                  peers.${pool} = {
                    inherit psk;
                    inbound.api = {
                      proto = "tcp";
                      port = 6443;
                    };
                  };
                  peers.${registrarID} = lib.mkIf (!physical) {
                    inherit psk;
                    inbound.api = {
                      proto = "tcp";
                      port = 6443;
                    };
                  };
                };
                idr.preset.enable = false;
                systemd.service = {
                  wantedBy = lib.mkForce [];
                  serviceConfig.User = "root";
                };
                process.argv = lib.mkBefore [
                  "${bin}/kube-apiserver"
                  "--etcd-servers=http://127.0.0.1:2379"
                  "--bind-address=::"
                  "--advertise-address=10.203.0.1"
                  "--service-cluster-ip-range=10.96.0.0/16${lib.optionalString (!physical) ",fd44::/112"}"
                  "--authorization-mode=Node,RBAC"
                  "--enable-admission-plugins=NodeRestriction"
                  "--disable-admission-plugins=ServiceAccount"
                  "--anonymous-auth=false"
                  "--client-ca-file=/var/lib/pki/clients.pem"
                  "--tls-cert-file=/var/lib/pki/api.crt"
                  "--tls-private-key-file=/var/lib/pki/api.key"
                  "--service-account-issuer=https://kubernetes.default.svc"
                  "--service-account-signing-key-file=/var/lib/pki/sa.key"
                  "--service-account-key-file=/var/lib/pki/sa.pub"
                  "--kubelet-preferred-address-types=Hostname"
                  "--kubelet-certificate-authority=/var/lib/pki/${
                    if physical
                    then "ca"
                    else "serving-ca"
                  }.crt"
                  "--kubelet-client-certificate=/var/lib/pki/caller.crt"
                  "--kubelet-client-key=/var/lib/pki/caller.key"
                  # As kubernetes-control-plane sets it. Otherwise a stop waits
                  # up to a minute for the clients' watches.
                  "--shutdown-send-retry-after=true"
                ];
                services.store = {
                  idr.network.join = "api";
                  process.argv = ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/worker-test"];
                  systemd.service.serviceConfig = {
                    Type = "notify";
                    User = "root";
                  };
                };
              };
            };
          };
        testScript = {nodes, ...}: let
          node = nodes.beta.system.services.worker.idr.kubernetes-node;
        in
          ''
            physical = ${
              if physical
              then "True"
              else "False"
            }
            follower = ${
              if rotating
              then "gamma"
              else "None"
            }
            workers = ${
              if physical
              then "[beta, gamma]"
              else "[]"
            }
            worker_vm = "${lib.getExe nodes.beta.system.build.vm}"
            pool = "${ipv4Pool}"
            box = "${box}"
            older = "${older}"
            # The previous version of Kubernetes and the present one.
            versions = ["${lib.versions.major pkgs.kubernetes.version}.${older}", "${lib.versions.majorMinor pkgs.kubernetes.version}"]
            store = {
                "shared": "${payload "shared"}/share/color",
                "image": "${remote.image}:latest",
                "unsignedImage": "${unsigned.image}:latest",
                "archive": "${remote}",
                "unsignedArchive": "${unsigned}",
                "closure": "${remote.idrImageClosure}",
                "payload": "${payload "remote"}",
                "key": "${signingKey}",
                "roots": "${nodes.beta.system.services.worker.services.containerd.idr.containerd.paths.root}/io.containerd.snapshotter.v1.nix/gcroots/",
            }
            identity = "${node.identityFile}"
            ready = "${lib.escapeShellArgs node.readyCheck}"
            capable = "${lib.escapeShellArgs node.capabilityChecks.user-namespaces}"
          ''
          + builtins.readFile ./fixture.py
          + builtins.readFile (
            if upgrade
            then ./upgrade.py
            else if rotating
            then ./authorities.py
            else ./worker.py
          );
      });
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks = lib.genAttrs' ["physical" "mesh" "upgrade" "authorities"] (variant: lib.nameValuePair "kubernetes-node-${variant}" (check variant));
    };
}
