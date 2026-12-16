top: {lib, ...}: let
  k = top.idr-lib.kubernetes;
  endpoint = "eeeeeeeeeeee";
  candidates = "bbbbbbbbbbbb";
  publisher = "aaaaaaaaaaaa";
  depotPublisher = "dddddddddddd";
  leaf = name: {
    cert.path = "/var/lib/pki/${name}.crt";
    certKey.path = "/var/lib/pki/${name}.key";
  };
  api = name: {
    server = "https://127.0.0.1:6443";
    tlsServerName = "${endpoint}.mesh";
    caFile = "/var/lib/pki/ca.crt";
    client = leaf name;
  };
  modes = pkgs: namespace:
    pkgs.writeText "permissions.yaml" ''
      apiVersion: batch/v1
      kind: CronJob
      metadata:
        name: permissions
        namespace: ${namespace}
      spec:
        schedule: "0 * * * *"
        suspend: true
        jobTemplate:
          spec:
            template:
              spec:
                restartPolicy: Never
                containers:
                - name: reader
                  image: example.test/reader
                  volumeMounts:
                  - {name: keys, mountPath: /keys}
                volumes:
                - name: keys
                  secret:
                    secretName: reader
                    defaultMode: 0400
                    items:
                    - {key: run, path: run, mode: 0500}
    '';
  # The change relaxes the Pod Security level and drops a controller.
  declaration = pkgs: changed: {
    name = "blue";
    publisher = "writer";
    maintenance = "blue:drain";
    wait = true;
    api = (api "writer") // {server = "https://${endpoint}.mesh:6443";};
    namespaces.shop =
      {
        writers = ["bootstrap"];
        files = [(modes pkgs "shop")];
        resources = [
          {
            apiVersion = "v1";
            kind = "ConfigMap";
            metadata.name = "orders";
            data.color = "green";
          }
        ];
      }
      // (
        if changed
        then {podSecurity = "baseline";}
        else {
          controllers."blue:monitor" = [
            {
              apiGroups = [""];
              resources = ["configmaps"];
              verbs = ["get"];
            }
          ];
        }
      );
  };
  # Another team's, with a publisher of its own.
  depot = {
    name = "depot";
    publisher = "depot";
    maintenance = "blue:drain";
    api = (api "depot") // {server = "https://${endpoint}.mesh:6443";};
    namespaces.depot-east = {
      writers = ["bootstrap"];
      resources = [
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata.name = "stock";
          data.bolts = "12";
        }
      ];
    };
  };
in {
  perSystem = {pkgs, ...}: {
    checks.kubernetes-bootstrap = pkgs.testers.runNixOSTest ({
      meshFixture,
      config,
      ...
    }: let
      psk = meshFixture.secret "psk";
      reg = config.nodes.alpha.system.services.reg.idr.kubernetes-registrar;
      bundle = declaration: (top.idr-lib.kubernetesState pkgs declaration).bootstrap;
      states = {
        blue.bundle = bundle (declaration pkgs false);
        depot = {
          bundle = bundle depot;
          allowed.namespaces = ["depot-*"];
        };
      };
      limited = allowed: {
        inherit (states.depot) bundle;
        allowed = {podSecurity = "restricted";} // allowed;
      };
      # By the reason.
      refused = {
        "may not have the namespace depot-east" = {depot = limited {namespaces = ["depot" "east*"];};};
        "may not have a Pod Security level below restricted in the namespace depot-east" = {
          depot = limited {namespaces = ["depot-east"];} // {bundle = bundle (lib.recursiveUpdate depot {namespaces.depot-east.podSecurity = "baseline";});};
        };
        "Several states declare the namespace shop: blue, depot" = {
          inherit (states) blue;
          depot.bundle = bundle (depot // {namespaces.shop = {};});
        };
        "needs the bundle of the declaration shop" = {shop = {inherit (states.depot) bundle;};};
      };
      refusals = pkgs.runCommand "kubernetes-bootstrap-refusals" {} (lib.concatStrings (lib.mapAttrsToList (reason: states: let
          inputs = pkgs.writers.writeJSON "inputs.json" {
            inherit states;
            cluster = "blue";
            enrollment = null;
            grants = [];
            infrastructure = [];
            isolation = null;
            inventories = {};
          };
        in ''
          ${lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-kubernetes-bootstrap} prepare ${inputs} plan 2> "$out" || true
          grep -F ${lib.escapeShellArg reason} "$out"
        '')
        refused));
      publishes = id: declaration: {
        imports = [top.self.modules.service.kubernetes-state];
        idr.mesh = {
          inherit id;
          peers.${endpoint} = {inherit psk;};
        };
        idr.kubernetes-state = declaration;
        systemd.services.switch.after = ["initialize-apply.service" "initialize-switch.service"];
        systemd.service = {
          requires = ["initialize-apply.service"];
          after = ["initialize-apply.service"];
        };
      };
      agent = {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "idr:test-agent";
        rules = [
          {
            apiGroups = [""];
            resources = ["services"];
            verbs = ["get"];
          }
        ];
      };
      preissued = subjects: {
        inherit (agent) apiVersion;
        kind = "ClusterRoleBinding";
        metadata.name = "cilium";
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = agent.metadata.name;
        };
        inherit subjects;
      };
      # A component that the change removes. What holds data stays.
      component = let
        metadata = {
          name = "component";
          namespace = "idr-addons";
        };
        labels.app = "component";
        workload = kind: name: volumes: {
          apiVersion = "apps/v1";
          inherit kind;
          metadata = metadata // {inherit name;};
          spec = {
            selector.matchLabels = labels;
            template = {
              metadata = {inherit labels;};
              spec = {
                serviceAccountName = metadata.name;
                containers = [
                  {
                    name = "component";
                    image = "example.test/component";
                  }
                ];
                inherit volumes;
              };
            };
          };
        };
        claim = {
          accessModes = ["ReadWriteOnce"];
          resources.requests.storage = "1Gi";
        };
      in [
        {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit metadata;
        }
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          inherit metadata;
          data.mode = "on";
        }
        {
          apiVersion = "v1";
          kind = "Service";
          inherit metadata;
          spec = {
            selector = labels;
            ports = [{port = 80;}];
          };
        }
        (workload "Deployment" "component" [])
        {
          apiVersion = "v1";
          kind = "Pod";
          metadata = metadata // {name = "waiting";};
          spec.containers = [
            {
              name = "waiting";
              image = "example.test/waiting";
            }
          ];
        }
        (workload "DaemonSet" "scratch" [
          {
            name = "scratch";
            ephemeral.volumeClaimTemplate.spec = claim;
          }
        ])
        {
          apiVersion = "v1";
          kind = "PersistentVolumeClaim";
          inherit metadata;
          spec = claim;
        }
      ];
      infrastructure = changed: [
        {
          hostUsers = lib.optional (!changed) {
            namespace = "idr-addons";
            serviceAccount = "operator";
          };
          files = [
            (pkgs.writeText "operator.yaml" ''
              apiVersion: v1
              kind: Namespace
              metadata:
                name: idr-addons
              ---
              apiVersion: apiextensions.k8s.io/v1
              kind: CustomResourceDefinition
              metadata:
                name: switches.example.test
              spec:
                group: example.test
                names:
                  kind: Switch
                  plural: switches
                scope: Namespaced
                versions:
                - name: v1
                  served: true
                  storage: true
                  subresources:
                    status: {}
                  schema:
                    openAPIV3Schema:
                      type: object
                      properties:
                        status:
                          type: object
                          properties:
                            observed:
                              type: boolean
                        spec:
                          type: object
                          properties:
                            mode:
                              type: string
                            report:
                              type: string
            '')
          ];
        }
        {
          files = [
            (pkgs.writers.writeJSON "grants.json" {
              apiVersion = "v1";
              kind = "List";
              items =
                [
                  (agent
                    // {
                      rules = map (rule: rule // {verbs = rule.verbs ++ lib.optional changed "list";}) agent.rules;
                    })
                ]
                # The change moves this binding to the grants.
                ++ lib.optional (!changed) (preissued [
                  {
                    apiGroup = "rbac.authorization.k8s.io";
                    kind = "User";
                    name = "preissued-agent";
                  }
                ])
                # Withdrawn again when the change is rolled back
                ++ lib.optional changed {
                  inherit (agent) apiVersion kind;
                  metadata.name = "idr:test-added";
                  rules = [];
                };
            })
          ];
        }
        {
          files = [(modes pkgs "idr-addons")];
          resources =
            [
              {
                apiVersion = "example.test/v1";
                kind = "Switch";
                metadata = {
                  name = "operator";
                  namespace = "idr-addons";
                };
                spec.mode =
                  if changed
                  then "green"
                  else "blue";
              }
            ]
            ++ lib.optionals (!changed) component;
        }
      ];
      inventories = changed: {
        roles = {
          inherit (agent) apiVersion kind;
          resources = lib.optional changed (agent // {metadata.name = "idr:test-moved";});
        };
        fixture = {
          apiVersion = "example.test/v1";
          kind = "Switch";
          plural = "switches";
          resources = lib.optional (!changed) {
            apiVersion = "example.test/v1";
            kind = "Switch";
            metadata = {
              name = "granted";
              namespace = "idr-addons";
            };
            spec.report.__idrNamespaceUID = "shop";
          };
        };
      };
      grants =
        config.nodes.alpha.system.services.drain.idr.kubernetes-drain-controller.resources
        ++ k.servingApproverResources {
          inherit (reg) enrollment;
          users = ["blue:approver"];
        };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "kubernetes-bootstrap";
      globalTimeout = 30 * 60;
      defaults = {
        imports = with top.self.modules.nixos; [kubernetes-bootstrap kubernetes-drain];
        system.services.initialize = {
          imports = [top.self.modules.service.kubernetes-bootstrap];
          idr.mesh = {
            id = candidates;
            peers.${endpoint} = {inherit psk;};
          };
          idr.kubernetes-bootstrap = {
            cluster = "blue";
            api = (api "bootstrap") // {server = "https://${endpoint}.mesh:6443";};
            inherit states;
            enrollment = reg.bootstrap;
            timeout = 600;
            inherit grants;
            isolation = lib.mkMerge [
              config.nodes.alpha.system.services.drain.idr.kubernetes-drain-controller.isolation
              {
                hotplug = [
                  {
                    namespace = "guests";
                    requester = "virt-controller";
                  }
                ];
                requesters.fixture = "bootstrap";
              }
            ];
            infrastructure = infrastructure false;
            inventories = inventories false;
            apiServers = [
              {
                clientCAFile = "/var/lib/pki/clients.pem";
                flags.requestheader-client-ca-file = "/var/lib/pki/proxy.pem";
              }
            ];
          };
        };
      };
      nodes.alpha = {
        imports = [top.self.modules.nixos.kubernetes-state];
        # A switch during boot, after the switch jobs skipped and before
        # multi-user.target, leaves its lock file behind.
        systemd.tmpfiles.rules = ["f /run/nixos/switch-to-configuration.lock 0600"];
        virtualisation.memorySize = lib.mkForce 3072;
        environment.systemPackages = [pkgs.openssl pkgs.kubectl pkgs.jq];
        environment.etc =
          lib.genAttrs ["admin" "writer" "depot" "registrar"] (name: {source = k.kubeconfigFile pkgs (api name);})
          // {refusals.source = refusals;};
        system.services = {
          drain = {
            imports = [top.self.modules.service.kubernetes-drain-controller];
            systemd.service.wantedBy = lib.mkForce [];
            idr.kubernetes-drain-controller = {
              api = api "drain";
              username = "blue:drain";
              port = 9444;
              serving = leaf "drain-server";
              bindingCommand = ["${pkgs.coreutils}/bin/false"];
              managedDaemonSets = ["idr-addons/worker"];
            };
          };
          reg = {
            imports = [top.self.modules.service.kubernetes-registrar];
            idr.mesh = {
              id = endpoint;
              peers = lib.genAttrs [candidates publisher depotPublisher] (_: {
                inherit psk;
                inbound.api = {
                  proto = "tcp";
                  port = 6443;
                };
              });
            };
            idr.network.links.root.proxies.api = {
              listen = "[::]:6443";
              target = "127.0.0.1:6443";
            };
            idr.kubernetes-registrar = {
              cluster = "blue";
              username = "blue:registrar";
              api = (api "registrar") // {server = "https://[::1]:6443";};
              serving = leaf "api";
              agentRole = agent.metadata.name;
            };
          };
          publish = publishes publisher (declaration pkgs false);
          publish-depot = publishes depotPublisher depot;
        };
        systemd.services = {
          db = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "notify";
              ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/kube-etcd --listen-client-urls=http://127.0.0.1:3379 --advertise-client-urls=http://127.0.0.1:3379 --listen-peer-urls=http://127.0.0.1:3380 --initial-advertise-peer-urls=http://127.0.0.1:3380 --initial-cluster=default=http://127.0.0.1:3380";
            };
          };
          api.serviceConfig.ExecStart = lib.escapeShellArgs [
            "${pkgs.kubernetes}/bin/kube-apiserver"
            "--etcd-servers=http://127.0.0.1:3379"
            "--bind-address=127.0.0.1"
            "--advertise-address=192.168.1.1"
            "--service-cluster-ip-range=10.96.0.0/16"
            "--authorization-mode=RBAC"
            "--client-ca-file=/var/lib/pki/clients.pem"
            "--requestheader-client-ca-file=/var/lib/pki/proxy.pem"
            "--requestheader-allowed-names=front-proxy"
            "--tls-cert-file=/var/lib/pki/api.crt"
            "--tls-private-key-file=/var/lib/pki/api.key"
            "--service-account-issuer=https://api.test"
            "--service-account-signing-key-file=/var/lib/pki/jwt.key"
            "--service-account-key-file=/var/lib/pki/jwt.pub"
          ];
        };
      };
      nodes.beta = {config, ...}: {
        assertions = let
          units = config.systemd.services;
        in [
          {
            assertion = config.idr.deploy.minimumActivationTimeout >= units.initialize-switch.serviceConfig.TimeoutStartSec + units.initialize-isolation.serviceConfig.TimeoutStartSec;
            message = "Activation must allow for bootstrap and the subsequent wait for Pod isolation.";
          }
        ];
        virtualisation = {
          memorySize = lib.mkForce 1536;
          writableStore = true;
        };
        specialisation.changed.configuration.system.services.initialize = {
          idr.kubernetes-bootstrap.states = lib.mkForce {blue.bundle = bundle (declaration pkgs true);};
          idr.kubernetes-bootstrap.infrastructure = lib.mkForce (infrastructure true);
          idr.kubernetes-bootstrap.grants = [(preissued [])];
          idr.kubernetes-bootstrap.inventories = lib.mkForce (inventories true);
          # Race the first managedFields transfer with a real status write.
          # Forward the original patch unchanged so the API rejects its test.
          # Reads must not start kubectl, which would dominate large plans.
          systemd.service.path = lib.mkBefore [
            (pkgs.writers.writeNuBin "kubectl" ''
              def --wrapped main [...args: string] {
                if "get" in $args { error make {msg: "Unexpected read through kubectl"} }
                if "patch" in $args and "--type=json" in $args and ("/run/switch-uid" | path exists) {
                  let tests = ($args | last | from json)
                  if $tests.0.value == (open --raw /run/switch-uid | str trim) {
                    let api = ["--kubeconfig" $args.1]
                    let target = ["switches.example.test" "operator" "-n" "idr-addons"]
                    let live = (^${pkgs.kubectl}/bin/kubectl ...$api get ...$target -o json | from json)
                    if $live.status?.observed? != true {
                      ^${pkgs.kubectl}/bin/kubectl ...$api patch ...$target --subresource=status --type=merge --field-manager=operator -p '{"status":{"observed":true}}' | ignore
                    }
                  }
                }
                exec ${pkgs.kubectl}/bin/kubectl ...$args
              }
            '')
          ];
        };
      };
      testScript = builtins.readFile ./bootstrap.py;
    });
  };
}
