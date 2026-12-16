# Enable Pod isolation on a running cluster: two workers on one machine, real
# kubelets and Pod user namespaces, two API servers. The bootstrap check
# covers the election, which a stub replaces here.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    k = top.idr-lib.kubernetes;
    bin = "${pkgs.kubernetes}/bin";
    pki = "/var/lib/fixture";
    ip = "10.203.0.1";
    second = "10.203.0.9";
    workers = {
      east = "10.204.0.2";
      west = "10.204.0.3";
    };
    node = name: "${name}.222222222222.mesh";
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
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    # Workers start with Kubernetes' default range, which they share. The
    # upgrade reserves a range for each. The worker module proves this and
    # more. Ask the running process, whose environment names its range.
    ranges = start: let
      ids = pkgs.writeText "ids-${toString start}" "kubelet:${toString start}:7208960\n";
    in ["${ids}:/etc/subuid" "${ids}:/etc/subgid"];
    capability = pkgs.writers.writeNu "user-namespace-capability" ''
      def main [unit: string] {
        let pid = ^systemctl show -p MainPID --value $"($unit).service" | str trim
        if $pid == "0" { exit 75 }
        let first = open --raw $"/proc/($pid)/environ" | decode utf-8 | split row (char nul) | where $it starts-with "FIRST_ID=" | first | split row "=" | last
        if $first == "65536" {
          print --stderr "kubelet shares the default ID range"
          exit 1
        }
        print v1
      }
    '';

    agent = namespace: name: users: {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {inherit name namespace;};
      spec = {
        selector.matchLabels.app = name;
        strategy = {
          type = "RollingUpdate";
          rollingUpdate = {
            maxSurge = 1;
            maxUnavailable = 0;
          };
        };
        template = {
          metadata.labels.app = name;
          spec =
            {
              serviceAccountName = name;
              automountServiceAccountToken = false;
              terminationGracePeriodSeconds = 1;
              containers = [
                {
                  name = "work";
                  image = "local.test/probe:v1";
                  imagePullPolicy = "Never";
                }
              ];
            }
            // users;
        };
      };
    };
    account = namespace: name: {
      apiVersion = "v1";
      kind = "ServiceAccount";
      metadata = {inherit name namespace;};
    };
    definition = {
      apiVersion = "apiextensions.k8s.io/v1";
      kind = "CustomResourceDefinition";
      metadata.name = "grants.example.test";
      spec = {
        group = "example.test";
        scope = "Cluster";
        names = {
          kind = "Grant";
          plural = "grants";
        };
        versions = [
          {
            name = "v1";
            served = true;
            storage = true;
            schema.openAPIV3Schema = {
              type = "object";
              x-kubernetes-preserve-unknown-fields = true;
            };
          }
        ];
      };
    };
    plan = drain: name: {
      isolated ? true,
      rollout ? "staged",
      corrected ? false,
      trusted ? ["agent" "stubborn"],
      granted ? ["apps"],
    }: let
      bundle = import ../../kubernetes-bootstrap/isolation.nix {
        inherit lib;
        cfg = {
          enable = isolated;
          controller = "blue:drain";
          inherit rollout;
          customOwners = [];
          daemonSets = ["apps/cache"];
          hotplug = [];
          launchers = [];
          rawDevices = [];
          requesters = {};
          statefulSetNamespaces = ["apps"];
          hostUsers =
            map (serviceAccount: {
              namespace = "infra";
              inherit serviceAccount;
            })
            trusted;
        };
      };
      inputs = pkgs.writers.writeJSON "inputs.json" {
        cluster = "blue";
        states = {};
        enrollment = null;
        infrastructure = [
          {
            files = [];
            resources = [
              {
                apiVersion = "v1";
                kind = "Namespace";
                metadata.name = "infra";
              }
              definition
              (account "infra" "agent")
              (account "infra" "stubborn")
              (agent "infra" "agent" (lib.optionalAttrs (!corrected) {hostUsers = true;}))
              (agent "infra" "stubborn" {hostUsers = true;})
            ];
          }
        ];
        grants = drain;
        isolation = {
          inherit (bundle) params;
          policies = bundle.resources;
          access = bundle.grants;
        };
        inventories.grants = {
          apiVersion = "example.test/v1";
          kindName = "Grant";
          plural = "grants";
          objects =
            map (ns: {
              apiVersion = "example.test/v1";
              kind = "Grant";
              metadata.name = ns;
              spec.namespaceUID.__idrNamespaceUID = ns;
            })
            granted;
        };
      };
    in
      pkgs.runCommand "plan-${name}" {nativeBuildInputs = [(pkgs.callPackage ../../kubernetes-bootstrap/manifests {})];} ''
        ${lib.getExe self.packages.${system}.idr-kubernetes-bootstrap} prepare ${inputs} "$out"
      '';
    plans = drain:
      lib.mapAttrs (plan drain) {
        before.isolated = false;
        staged = {};
        immediate.rollout = "immediate";
        # One component drops its need for an exception, the other does not.
        withdrawn = {
          rollout = "immediate";
          corrected = true;
          trusted = [];
          granted = [];
        };
      };
    worker = name: address: {config, ...}: let
      unit = name;
      drain = config.idr.kubernetes-drain;
      runtime = config.services.runtime.idr.containerd;
      placement = {
        idr.network.join = name;
        idr.slice = {
          enable = true;
          inherit (config.idr.slice) name;
        };
      };
    in {
      imports = [self.modules.service.kubernetes-drain];
      options.firstID = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 65536;
      };
      config = {
        systemd.service.enable = false;
        idr.slice.enable = true;
        idr.kubernetes-drain = {
          managementUnit = unit;
          identityFile = toString (pkgs.writeText "identity.json" (builtins.toJSON {
            version = 1;
            nodeName = node name;
            nodeIPs = [address];
          }));
          kubeletUnit = "${unit}-kubelet";
          cniUnit = "${unit}-cni";
          cniLifetime = "${unit}-cni.service";
          runtimeUnit = "${unit}-runtime";
          runtimeSocket = runtime.paths.socket;
          readyCheck = ["${pkgs.coreutils}/bin/true"];
          capabilities.user-namespaces = [capability "${unit}-kubelet"];
          controller = {
            host = "drain.test";
            port = 9444;
            caFile = "${pki}/ca.crt";
          };
          enrollment = {
            bindingFile = "${pki}/${node name}";
            signDrain = [
              (lib.getExe self.packages.${system}.idr-kubernetes-enrollment)
              "sign"
              (toString (pkgs.writeText "signer.json" (builtins.toJSON {
                cluster = "blue";
                state = "/run/${unit}-keys";
              })))
            ];
          };
        };
        services = {
          runtime = {
            imports = with self.modules.service; [placement containerd containerd-images];
            idr.sharedMounts = config.services.kubelet.idr.kubelet.runtimeMounts;
            idr.containerd = {
              cri.enable = true;
              admissionCheck = drain.closedCheck;
              images."k8s.io"."local.test/probe:v1" = image;
              settings.plugins."io.containerd.cri.v1.runtime".cni.conf_dir = "/etc/cni/${name}";
            };
          };
          cni = {
            idr.drain.check = drain.runtimeDrainedCheck;
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          };
          kubelet = {
            imports = [placement self.modules.service.kubelet];
            systemd.service = {
              path = [pkgs.shadow];
              serviceConfig.BindReadOnlyPaths = ranges config.firstID;
              environment.FIRST_ID = toString config.firstID;
              after = [runtime.imagesReadyUnit];
              requires = [runtime.imagesReadyUnit];
              unitConfig.ConditionPathExists = "${pki}/${name}.key";
            };
            idr.kubelet = {
              nodeName = node name;
              nodeIPs = [address];
              credentials = {
                mode = "preissued";
                api = api // {client = leaf name;};
                clientCAFile = api.caFile;
                serving = leaf "serving";
              };
              settings = {
                containerRuntimeEndpoint = "unix://${runtime.paths.socket}";
                inherit (runtime) imageServiceEndpoint;
                address = address;
                nodeStatusUpdateFrequency = "3s";
              };
            };
          };
        };
      };
    };
    upgraded = name: start: {
      system.services.${name} = {
        firstID = start;
        services.runtime.idr.drain.triggers = ["user-namespaces"];
      };
    };
    control = arguments: {serviceConfig.ExecStart = lib.concatStringsSep " " arguments;};
    apiserver = address:
      control [
        "${bin}/kube-apiserver"
        "--etcd-servers=http://127.0.0.1:2379"
        "--bind-address=${address}"
        "--secure-port=443"
        "--advertise-address=${address}"
        "--service-cluster-ip-range=10.96.0.0/16"
        "--authorization-mode=Node,RBAC"
        "--enable-admission-plugins=NodeRestriction"
        "--client-ca-file=${pki}/ca.crt"
        "--tls-cert-file=${pki}/api.crt"
        "--tls-private-key-file=${pki}/api.key"
        "--service-account-issuer=https://api.test"
        "--service-account-key-file=${pki}/sa.key"
        "--service-account-signing-key-file=${pki}/sa.key"
      ];
  in {
    checks.kubernetes-isolation = pkgs.testers.runNixOSTest {
      name = "kubernetes-isolation";
      nodes.machine = {config, ...}: let
        controller = config.system.services.controller.idr.kubernetes-drain-controller;
      in {
        imports = with self.modules.nixos; [sops secrets systemd network containerd containerd-images kubelet kubernetes-drain];
        virtualisation = {
          memorySize = 6144;
          cores = 6;
          diskSize = 8192;
          qemu.options = ["-cpu host"];
        };
        boot.kernelModules = ["overlay" "br_netfilter"];
        users.users.kubelet = {
          isSystemUser = true;
          group = "kubelet";
        };
        users.groups = {
          kubelet = {};
          fixture = {};
        };
        environment.systemPackages = with pkgs; [kubectl openssl jq iproute2 cri-tools self.packages.${system}.idr-kubernetes-bootstrap];
        environment.etc =
          {
            "admin".source = k.kubeconfigFile pkgs (api // {client = leaf "admin";});
            "bootstrap-config".source = k.kubeconfigFile pkgs (api // {client = leaf "bootstrap";});
            # Stands in for the mesh's declaration and lease.
            "election".source = pkgs.writers.writeNu "election" ''
              def --wrapped main [...args: string] {
                if "--json" in $args { print (open --raw /run/generation) }
              }
            '';
          }
          // lib.mapAttrs' (name: value: lib.nameValuePair "plans/${name}" {source = value;}) (plans controller.resources)
          // lib.mapAttrs' (name: _:
            lib.nameValuePair "cni/${name}/10-ptp.conflist" {
              text = builtins.toJSON {
                inherit name;
                cniVersion = "1.0.0";
                plugins = [
                  {
                    type = "ptp";
                    ipam = {
                      type = "host-local";
                      subnet =
                        if name == "east"
                        then "10.61.1.0/24"
                        else "10.61.2.0/24";
                    };
                  }
                ];
              };
            })
          workers;
        networking.nftables.enable = true;
        networking.hosts."127.0.0.1" = ["drain.test"];
        idr.network.namespaces =
          {
            root = {
              ipv4.address = ip;
              links =
                lib.mapAttrs (_: _: {
                  ipv4.enable = true;
                  inbound.https = {
                    proto = "tcp";
                    port = 443;
                  };
                })
                workers;
            };
          }
          // lib.mapAttrs (_: address: {
            ipv4.address = address;
            links.root.inbound.kubelet = {
              proto = "tcp";
              port = 10250;
            };
          })
          workers;
        specialisation = {
          west.configuration = upgraded "west" 33554432;
          both.configuration.imports = [(upgraded "west" 33554432) (upgraded "east" 16777216)];
        };
        system.services =
          lib.mapAttrs worker workers
          // {
            controller = {
              imports = [self.modules.service.kubernetes-drain-controller];
              systemd.service.unitConfig.ConditionPathExists = "${pki}/controller.key";
              idr.kubernetes-drain-controller = {
                api = api // {client = leaf "controller";};
                username = "blue:drain";
                serving = leaf "api";
                port = 9444;
                apiServers = [ip second];
                managedDaemonSets."apps/cache".hostPaths.state = "/run/cache";
                bindingCommand = [(pkgs.writers.writeNu "binding" ''def main [node: string] { print (open --raw $"${pki}/($node)") }'')];
              };
            };
          };
        systemd.targets.fixture = {};
        systemd.services = {
          store = (control ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/store"]) // {wantedBy = ["multi-user.target"];};
          api = apiserver ip;
          api2 = apiserver second;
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
      testScript = builtins.readFile ./isolation.py;
    };
  };
}
