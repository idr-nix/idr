# What only evaluation tells: the refusal of combinations that would not do
# what they say, what a farm's nodes give their balancer, and what the
# machines of the other checks do not show of the generated configuration,
# such as whom the balancer verifies and whose names it refuses. Two steps
# build: Envoy validates the balancer's configuration, with stand-ins for
# the files that the mesh gives it on the machine, and promtool tests the
# daemon's alerts.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    secret = name: {
      path = "/run/test-secrets/${name}";
      group = "keys";
      reloadTarget = "test-${name}.target";
      restartTarget = "test-${name}.target";
    };
    machine = modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd nix-grpc-store;};
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf password";
                };
              };
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "/dev/null";
                fsType = "ext4";
              };
              system.stateVersion = "26.11";
            }
          ]
          ++ modules;
      })
      .config;
    failing = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    store = modules: {
      imports = [top.self.modules.service.nix-grpc-store] ++ modules;
    };
    clientCa = pkgs.writeText "client-ca.pem" "";
    # A store that reads a private cache with cacheCredentials.
    cacheReader = niks3: [
      {
        system.services.s = store [
          {
            idr.mesh.id = "777777777777";
            idr.nix-grpc-store.niks3 =
              {
                url = "https://niks3.example.test";
                cacheCredentials.password = secret "cache-password";
              }
              // niks3;
          }
        ];
      }
    ];
    memberOf = id: roles: extra:
      store [
        {
          idr.mesh.id = id;
          idr.mesh.tls.caSecret = secret "${id}-ca";
          idr.envoy.gateways.farm = {
            id = "cccccccccccc";
            psk = {
              exec = "printf psk";
              secrets = {};
            };
          };
          idr.nix-grpc-store = {
            inherit roles;
            tls.mesh.enable = true;
            farm = {
              gateway = "farm";
              name = lib.mkDefault "main";
              members = ["aaaaaaaaaaaa" "bbbbbbbbbbbb"];
            };
            niks3 = {
              url = "https://niks3.example.test";
              cacheUrl = "https://cache.example.test";
              publicKeys = ["cache.example.test-1:AAAA"];
              tokenFile = secret "niks3-token";
            };
          };
        }
        extra
      ];

    storeLabels = {
      source = "store";
      endpoint = "nix-grpc-store";
      machine = "m1";
    };
    storeSeries = metric: extra: values: {
      series = "${metric}{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") (storeLabels // extra))}}";
      inherit values;
    };
    unavailableTest = let
      series = storeSeries "nix_grpc_unavailable";
      lowDisk = {reason = "low_disk";};
      # Beside a label `reason` of the operator's.
      localDaemon = {
        reason = "maintenance";
        exported_reason = "local_daemon";
      };
    in {
      interval = "1m";
      # Unavailable from 1m to 7m. Then drains, a builder that recovers in
      # between, and series of the same name from elsewhere.
      input_series = [
        (series lowDisk "0 1x6 0x3")
        (series localDaemon "0 1x6 0x3")
        (series {reason = "stopping";} "1x10")
        (series (lowDisk // {exported_reason = "stopping";}) "1x10")
        (series (lowDisk // {machine = "m2";}) "0 1x3 0 1x4")
        (series (lowDisk // {source = "other";}) "1x10")
        (series (lowDisk // {endpoint = "other";}) "1x10")
      ];
      alert_rule_test = map (minute: {
        alertname = "IdrNixGrpcBuilderUnavailable";
        eval_time = "${toString minute}m";
        exp_alerts = lib.optionals (lib.elem minute [6 7]) (map (extra: {
          exp_labels = storeLabels // extra;
          exp_annotations.summary = "Builder store on m1 takes no builds (${extra.exported_reason or extra.reason}).";
        }) [lowDisk localDaemon]);
      }) [5 6 7 8 10];
    };
    publishFailedTest = let
      series = storeSeries "nix_grpc_events_total";
      up = storeSeries "up";
      failed = {kind = "publish_failed";};
      # Beside a label `kind` of the operator's.
      relabelled = {
        kind = "ci";
        exported_kind = "publish_failed";
      };
      twice = [failed relabelled];
      restarted = failed // {machine = "m4";};
    in {
      interval = "1m";
      input_series = [
        # A first failure at 20m and a second at 45m.
        (up {} "1x65")
        (series failed "_x20 1x24 2x20")
        (up {kind = "ci";} "1x65")
        (series relabelled "_x20 1x24 2x20")
        # Failures from before monitoring began.
        (up {machine = "m2";} "1x65")
        (series (failed // {machine = "m2";}) "3x65")
        # The same, with failed scrapes at 25m and 26m.
        (up {machine = "m3";} "1x24 0x1 1x38")
        (series (failed // {machine = "m3";}) "3x24 stale _x1 3x38")
        # A daemon that restarts at 25m and fails again at 35m, which brings
        # the counter to its earlier value.
        (up {machine = "m4";} "1x24 0 1x39")
        (series restarted "1x24 stale _x9 1x30")
        # Earlier failures of a source whose labels change at 25m.
        (up {
          machine = "m5";
          team = "a";
        } "1x24 stale")
        (series (failed
          // {
            machine = "m5";
            team = "a";
          }) "3x24 stale")
        (up {
          machine = "m5";
          team = "b";
        } "_x25 1x40")
        (series (failed
          // {
            machine = "m5";
            team = "b";
          }) "_x25 3x40")
        # Other events, and series of the same name from elsewhere.
        (series {kind = "other";} "0+1x65")
        (series (failed // {exported_kind = "other";}) "0+1x65")
        (series (failed // {source = "other";}) "0+1x65")
        (series (failed // {endpoint = "other";}) "0+1x65")
      ];
      alert_rule_test =
        lib.mapAttrsToList (eval_time: firing: {
          alertname = "IdrNixGrpcPublishFailed";
          inherit eval_time;
          exp_alerts =
            map (extra: {
              exp_labels = storeLabels // extra;
              exp_annotations.summary = "Builder store on ${extra.machine or "m1"} failed to publish outputs to the cache in the last 15 minutes.";
            })
            firing;
        }) {
          "19m" = [];
          "21m" = twice;
          "28m" = twice;
          "34m" = twice;
          "36m" = [restarted];
          "41m" = [restarted];
          "45m" = twice ++ [restarted];
          "57m" = twice;
          "61m" = [];
        };
    };
    unplaceableTest = let
      leader = extra: storeSeries "nix_grpc_sched" ({kind = "leader";} // extra);
      builds = extra: storeSeries "nix_grpc_sched_system" ({kind = "unplaceable";} // extra);
      basic = {system = "x86_64-linux";};
      featured = basic // {features = "kvm";};
      # Beside labels of the operator's with the names of the daemon's.
      operator = {
        machine = "m3";
        kind = "ci";
        system = "production";
        features = "beta";
      };
      relabelled =
        operator
        // {
          exported_kind = "unplaceable";
          exported_system = "aarch64-linux";
          exported_features = "big-parallel";
        };
    in {
      interval = "1m";
      input_series = [
        # Leads until 5m, and keeps its last values.
        (leader {} "1x5 0x4")
        (builds basic "0 2x9")
        (builds featured "0 1x9")
        # Placed within the minute, and builds that only wait for a free builder.
        (builds {system = "riscv64-linux";} "0 1 0x8")
        (builds (basic // {kind = "queued";}) "5x10")
        # A follower, beside leaders of another service and endpoint.
        (leader {machine = "m2";} "0x10")
        (leader {
          machine = "m2";
          source = "other";
        } "1x10")
        (leader {
          machine = "m2";
          endpoint = "other";
        } "1x10")
        (builds (basic // {machine = "m2";}) "2x10")
        (leader (operator // {exported_kind = "leader";}) "1x10")
        (builds relabelled "0 1x9")
        (builds (relabelled
          // {
            kind = "unplaceable";
            exported_kind = "queued";
          }) "5x10")
      ];
      alert_rule_test =
        lib.mapAttrsToList (eval_time: firing: {
          alertname = "IdrNixGrpcBuildUnplaceable";
          inherit eval_time;
          exp_alerts =
            map ({
              labels,
              wanted,
            }: {
              exp_labels = storeLabels // {kind = "unplaceable";} // labels;
              exp_annotations.summary = "Scheduler store on ${labels.machine or "m1"} has builds that no builder can take, for system ${wanted}.";
            })
            firing;
        }) (let
          stillLed = [
            {
              labels = relabelled;
              wanted = "aarch64-linux with features big-parallel";
            }
          ];
          all =
            [
              {
                labels = basic;
                wanted = "x86_64-linux with no extra features";
              }
              {
                labels = featured;
                wanted = "x86_64-linux with features kvm";
              }
            ]
            ++ stillLed;
        in {
          "1m" = [];
          "2m" = all;
          "5m" = all;
          "6m" = stillLed;
        });
    };

    schedulerMissingTest = let
      farm = {idr_nix_grpc_farm = "cccccccccccc:other";};
      leader = extra: storeSeries "nix_grpc_sched" (farm // {kind = "leader";} // extra);
    in {
      interval = "1m";
      input_series =
        [
          # Two services of the farm, the second beside a label `kind` of the
          # operator's. The lead passes to it from 10m to 14m. Nobody leads
          # from 21m to 34m, first with zeros and then without metrics, and
          # from 37m to 46m, first without metrics and then with zeros. The
          # second's last lead ends without a staleness marker, as when its
          # collector dies.
          (leader {source = "first";} "1x9 0x14 stale _x18 0x1 1x4")
          (leader {
            source = "second";
            machine = "m2";
            kind = "ci";
            exported_kind = "leader";
          } "0x13 1x6 0x3 stale _x8 1x2")
        ]
        # What must not stand in for the farm's leader.
        ++ map (extra: leader extra "1x50") [
          {idr_nix_grpc_farm = "dddddddddddd:other";}
          {idr_nix_grpc_farm = "cccccccccccc:main";}
          {idr_nix_grpc_farm = "";}
          {endpoint = "other";}
          {kind = "queued";}
          {exported_kind = "queued";}
        ];
      alert_rule_test = map (minute: {
        alertname = "IdrNixGrpcFarmSchedulerMissing";
        eval_time = "${toString minute}m";
        exp_alerts = lib.optional (lib.elem minute [26 33 42 45]) {
          exp_labels = farm;
          exp_annotations.summary = "Nix farm other on gateway cccccccccccc has no active scheduler.";
        };
      }) [13 15 25 26 33 34 41 42 45 46];
    };

    # Has the alerts of its machine tested.
    collector = lib.modules.importApply ../../telemetry/checks/collector.nix {
      inherit top;
      meshId = "7e1e00000001";
    };

    # A standalone store that listens on IPv4 alone, and a client whose
    # build machine has two systems.
    standalone = machine [
      collector
      {
        system.services.store = store [
          {
            idr.mesh.id = "111111111111";
            idr.mesh.tls.caSecret = secret "ca";
            idr.telemetry.alerts = {
              idr-nix-grpc-store-builder.tests = [unavailableTest];
              idr-nix-grpc-store-cache.tests = [publishFailedTest];
              idr-nix-grpc-store-scheduler.tests = [unplaceableTest];
            };
            idr.network.links.physical.publish.grpc = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 50051;
            };
            idr.nix-grpc-store = {
              listen = "0.0.0.0:50051";
              metricsListen = "[::]:9464";
              niks3.url = "https://niks3.example.test";
              tls.mesh.enable = true;
              tls.clientCaFile = clientCa;
              accessRules = {
                ci = {
                  priority = 10;
                  cn = "ci-*";
                  role = "trusted";
                };
                release = {
                  priority = 20;
                  cn = "Release Engineering *";
                  role = "read-only";
                };
              };
            };
          }
        ];
        idr.nix-grpc-store.client = {
          enable = true;
          profiles.store = {
            address = "store.example.test:50051";
            parameters = {
              client-cert = secret "ci-cert";
              client-key = secret "ci-key";
              system = "riscv64-linux";
            };
          };
          buildMachines.store = {
            profile = "store";
            systems = ["x86_64-linux" "aarch64-linux"];
            maxJobs = 8;
            supportedFeatures = ["big-parallel"];
          };
        };
      }
    ];

    # A service of modules.service.nix-daemon.
    nixDaemon = id: extra: {
      imports = [top.self.modules.service.nix-daemon extra];
      idr.mesh.id = id;
      idr.nix-daemon.root = lib.mkDefault "/srv/nix-daemons/${id}";
    };
    psk = {
      exec = "printf psk";
      secrets = {};
    };

    # Two workloads behind one nix-daemon, one behind a daemon of its own,
    # and one that needs no trust behind another.
    shared = maxJobs:
      machine [
        {
          system.services.ci = nixDaemon "999999999999" {
            idr.nix-daemon.settings = {
              max-jobs = 2;
              substituters = [];
              extra-substituters = ["https://corp-cache.example.test"];
              trusted-public-keys = ["local-cache.example.test-1:AAAA"];
              extra-trusted-public-keys = "corp-cache.example.test-1:AAAA";
              secret-key-files = ["/var/lib/nix-ci/signing-key"];
            };
          };
          system.services.reads = nixDaemon "a1a1a1a1a1a1" {};
          # Root's, which the daemons leave out.
          nix.settings = {
            post-build-hook = "/etc/nix/upload";
            secret-key-files = ["/etc/nix/signing-key"];
          };
        }
        {
          system.services =
            lib.genAttrs ["first" "second"] (name:
              store [
                {
                  idr.mesh.id =
                    if name == "first"
                    then "222222222222"
                    else "333333333333";
                  idr.nix-grpc-store = {
                    networkTrust = true;
                    metricsListen = "[::]:9464";
                    inherit maxJobs;
                  };
                }
              ])
            // {
              isolated = store [
                {
                  idr.mesh.id = "444444444444";
                  idr.nix-grpc-store = {
                    networkTrust = true;
                    backend.daemon = "ci";
                    niks3 = {
                      url = "https://niks3.example.test";
                      cacheUrl = "https://cache.example.test";
                      publicKeys = ["cache.example.test-1:AAAA"];
                    };
                  };
                }
              ];
              scheduling = store [
                {
                  idr.mesh.id = "a2a2a2a2a2a2";
                  idr.nix-grpc-store = {
                    roles = ["scheduler"];
                    networkTrust = true;
                    backend.daemon = "reads";
                  };
                }
              ];
            };
        }
      ];
    sharing = shared 4;

    # A farm: a combined node, a builder of another service and the
    # gateway, which takes what it knows of them from their modules.
    combined = machine [
      {
        system.services.node = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
          # The gateway is the farm's forward proxy too.
          idr.envoy.gateways.farm.egress = {
            listeners = [];
            forwardProxy = {
              hostnames = ["niks3.example.test" "cache.example.test"];
              tls = false;
            };
          };
          idr.nix-grpc-store = {
            listen = "[::]:50055";
            farm = {
              domains = ["farm.example.test"];
              systems = ["x86_64-linux" "aarch64-linux"];
              tunnel = {
                names = ["worker-*"];
                spiffeId = "spiffe://tunnel.example.test/farm/worker/";
              };
            };
          };
        };
      }
    ];
    worker = machine [{system.services.worker = memberOf "bbbbbbbbbbbb" ["builder"] {idr.nix-grpc-store.metricsListen = "[::]:9464";};}];
    # A scheduler alone, of a service of its own, of another farm on the
    # same gateway.
    scheduler = machine [
      collector
      {
        system.services.sched = memberOf "dddddddddddd" ["scheduler"] {
          idr.telemetry.alerts.idr-nix-grpc-store-farm-cccccccccccc-other.tests = [schedulerMissingTest];
          idr.nix-grpc-store.metricsListen = "[::]:9464";
          idr.nix-grpc-store.farm = {
            name = "other";
            members = lib.mkForce [];
            nodesPort = 50062;
            domains = ["other.example.test"];
          };
        };
      }
    ];
    # A farm whose nodes and gateway know each other by the mesh alone,
    # with its domain for clients and a listener for mesh services.
    tokens.providers.sso = {
      issuer = "https://auth.example.test";
      audience = "farm";
      rules = [{scopes = ["write"];}];
    };
    plain = machine [
      {
        system.services.node = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
          idr.mesh.tls.caSecret = lib.mkForce null;
          idr.nix-grpc-store = {
            tls.mesh.enable = lib.mkForce false;
            oidc = tokens;
            farm = {
              domains = ["farm.example.test"];
              meshClients = {
                port = 50061;
                services = ["bbbbbbbbbbbb"];
              };
            };
          };
        };
      }
    ];
    plainGateway = machine [
      {
        system.services.farm-gateway = {
          imports = [
            top.self.modules.service.envoy
            plain.system.services.node.idr.nix-grpc-store.farm.module
          ];
          idr.mesh.id = "cccccccccccc";
          # A mesh service that uses the farm.
          idr.mesh.peers.bbbbbbbbbbbb.psk = {
            exec = "printf psk";
            secrets = {};
          };
        };
      }
    ];
    # The routes of a virtual host, in whichever route table has it.
    routesIn = files: host:
      lib.concatMap (file:
        lib.concatMap (table: lib.concatMap (entry: entry.routes) (lib.filter (entry: entry.name == host) (table.virtual_hosts or [])))
        (builtins.fromJSON (builtins.unsafeDiscardStringContext file.source.text)).resources)
      (lib.attrValues (lib.filterAttrs (path: _: lib.hasPrefix "xds/routes/" path) files));
    plainRoutes = routesIn plainGateway.system.services.farm-gateway.configData;
    gateway = machine [
      {
        # For the forward proxy's destinations.
        networking.nameservers = ["192.0.2.53"];
        system.services.farm-gateway = {
          imports = [
            top.self.modules.service.envoy
            combined.system.services.node.idr.nix-grpc-store.farm.module
            worker.system.services.worker.idr.nix-grpc-store.farm.module
            scheduler.system.services.sched.idr.nix-grpc-store.farm.module
          ];
          idr.mesh.id = "cccccccccccc";
          idr.mesh.tls.caSecret = secret "gateway-ca";
          idr.forwardProxy.enable = true;
          idr.nix-grpc-store-farm.main = {
            listeners = {
              clients = {
                port = 50051;
                sources = ["192.0.2.0/24"];
                tls = {
                  certFile = secret "farm-cert";
                  keyFile = secret "farm-key";
                  clientCaFile = clientCa;
                };
              };
              token = {
                port = 50443;
                publish = true;
                sources = top.idr-lib.allNetworks;
                clients = ["bbbbbbbbbbbb"];
                tls = {
                  certFile = secret "token-cert";
                  keyFile = secret "token-key";
                };
              };
              # Clients known by their SPIFFE IDs, of the mesh's services.
              spiffe = {
                port = 50071;
                sources = ["2001:db8:1::/64"];
                publish = false;
                clients = ["bbbbbbbbbbbb"];
                tls.clientSpiffeBundlesFile = "/run/idr-mesh/trust/spiffe.json";
              };
              withdrawn = {
                port = 50081;
                sources = ["192.0.2.1"];
                publish = false;
              };
            };
            # Builders behind tunnels, whose names the nodes give.
            tunnel = {
              port = 9443;
              sources = ["198.51.100.0/24" "2001:db8:2::/64"];
              tls = {
                certFile = secret "farm-cert";
                keyFile = secret "farm-key";
                upstream = {
                  caFile = clientCa;
                  certFile = secret "tunnel-cert";
                  keyFile = secret "tunnel-key";
                };
              };
            };
          };
        };
      }
    ];
    balancer = gateway.system.services.farm-gateway.idr.nix-grpc-store-farm.main;
    envoyFiles = gateway.system.services.farm-gateway.configData;
    resources = kind:
      (builtins.fromJSON (builtins.unsafeDiscardStringContext
        envoyFiles."xds/${kind}/${
          if kind == "clusters"
          then "cds"
          else "lds"
        }.json".source.text)).resources;
    routeTable = name:
      lib.head (lib.concatMap (file: let
        content = builtins.fromJSON (builtins.unsafeDiscardStringContext file.source.text);
      in
        lib.filter (route: route.name == name) content.resources)
      (lib.attrValues (lib.filterAttrs (path: _: lib.hasPrefix "xds/routes/" path) envoyFiles)));
    routesOf = name: (lib.head (routeTable name).virtual_hosts).routes;
    bootstrap = builtins.fromJSON (builtins.unsafeDiscardStringContext envoyFiles."envoy.json".source.text);
    # A TLS context that verifies peers by the mesh's bundle map, and by
    # exact SPIFFE IDs: `count` of them, or any number but none.
    verifiesNodes = tls: count: let
      combined = tls.common_tls_context.combined_validation_context or {};
      matchers = combined.default_validation_context.match_typed_subject_alt_names or [];
      sds = combined.validation_context_sds_secret_config or {};
    in
      lib.hasPrefix "mesh-spiffe-" (sds.name or "")
      && sds.sds_config.path_config_source.watched_directory.path or "" == "/run/idr-mesh/trust"
      && matchers != []
      && (count == null || lib.length matchers == count)
      && lib.all (m: m.san_type == "URI" && lib.hasPrefix "spiffe://" (m.matcher.exact or "")) matchers;

    # Two farms on one gateway, each with tunnels, at the same port for
    # their nodes, and each with a SPIFFE path of its own for the gateway.
    twoFarms = machine [
      {
        system.services.g = {
          imports = [top.self.modules.service.nix-grpc-store-farm];
          idr.mesh.id = "cccccccccccc";
          idr.mesh.tls.caSecret = secret "ca";
          idr.nix-grpc-store-farm =
            lib.mapAttrs (name: port: {
              scheduler.id = "aaaaaaaaaaaa";
              systems = ["x86_64-linux"];
              tls.mesh.enable = true;
              spiffe = name;
              tunnel.port = port;
            }) {
              a = 9000;
              b = 9001;
            };
        };
      }
    ];
    incompleteFarm = machine [
      {
        system.services.g = {
          imports = [top.self.modules.service.nix-grpc-store-farm];
          idr.mesh.id = "cccccccccccc";
          idr.mesh.tls.caSecret = secret "ca";
          idr.nix-grpc-store-farm.f = {
            scheduler.id = "aaaaaaaaaaaa";
            systems = ["x86_64-linux"];
            tls.mesh.enable = true;
            listeners.ci = {
              port = 50051;
              publish = true;
              sources = [(lib.mkIf false "192.0.2.1")];
            };
            tunnel.port = 9000;
          };
        };
      }
    ];
    # Two farms whose nodes have no mesh certificates.
    twoPlainFarms = machine [
      {
        system.services.g = {
          imports = [top.self.modules.service.nix-grpc-store-farm];
          idr.mesh.id = "cccccccccccc";
          idr.nix-grpc-store-farm =
            lib.mapAttrs (_: nodesPort: {
              scheduler.id = "aaaaaaaaaaaa";
              systems = ["x86_64-linux"];
              inherit nodesPort;
            }) {
              a = 50052;
              b = 50062;
            };
        };
      }
    ];
    # A rule that nix-grpc-daemon would refuse when it starts.
    unreadableRule = machine [
      {
        system.services.s = store [
          {
            idr.mesh.id = "555555555555";
            idr.mesh.tls.caSecret = secret "ca";
            idr.nix-grpc-store = {
              tls.mesh.enable = true;
              oidc.providers.a = {
                issuer = "https://a.example.test";
                audience = "x";
                rules = [
                  {
                    bound_subject = "repo:example/app:ref:refs/heads/main";
                    scopes = ["trusted"];
                  }
                ];
              };
            };
          }
        ];
      }
    ];

    # A store behind an ingress that gives every caller write access, and
    # that listens where its gateway cannot connect.
    openIngress = machine [
      {
        system.services.s = store [
          {
            idr.mesh.id = "555555555555";
            idr.envoy.gateways.public = {
              id = "eeeeeeeeeeee";
              psk = {
                exec = "printf psk";
                secrets = {};
              };
            };
            idr.nix-grpc-store = {
              listen = "[::1]:50051";
              ingress = {
                gateways = ["public"];
                domains = ["store.example.test"];
              };
              networkTrust = true;
            };
          }
        ];
      }
    ];

    # Each misconfiguration, and words of the message that refuses it.
    refused = {
      "which one farm of a gateway at most may have" = twoFarms;
      "which one farm of a gateway at most may lack" = twoPlainFarms;
      "the gateway's own certificate is the caller" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "666666666666";
              idr.nix-grpc-store = {
                roles = ["builder"];
                tls = {
                  certFile = secret "tunnel-cert";
                  keyFile = secret "tunnel-key";
                  clientCaFile = clientCa;
                };
                scheduler = "farm.example.test:50053";
                tunnel.balancers = ["farm.example.test:9443"];
              };
            }
          ];
        }
      ];
      "tunnel.balancers and networkTrust exclude each other" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "666666666666";
              idr.nix-grpc-store = {
                roles = ["builder"];
                tls = {
                  certFile = secret "tunnel-cert";
                  keyFile = secret "tunnel-key";
                };
                scheduler = "farm.example.test:50053";
                tunnel.balancers = ["farm.example.test:9443"];
                networkTrust = true;
              };
            }
          ];
        }
      ];
      "ports must differ: 50052" = twoFarms;
      "know the gateway by different SPIFFE paths" = twoFarms;
      "nothing tells its callers apart" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
            }
          ];
        }
      ];
      "and a published port exclude each other" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.network.links.physical.publish.grpc = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 50051;
              };
              idr.nix-grpc-store = {
                networkTrust = true;
              };
            }
          ];
        }
      ];
      "networkTrust and ingress.gateways exclude each other" = openIngress;
      "or a store behind ingress.gateways, listens where" = openIngress;
      "networkTrust and farm.domains exclude each other" = [
        {
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.mesh.tls.caSecret = lib.mkForce null;
            idr.nix-grpc-store = {
              tls.mesh.enable = lib.mkForce false;
              networkTrust = true;
              trustClients = true;
              farm.domains = ["farm.example.test"];
            };
          };
        }
      ];
      "with rules, the provider itself takes no" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.mesh.tls.caSecret = secret "ca";
              idr.nix-grpc-store = {
                tls.mesh.enable = true;
                oidc.providers.a = {
                  issuer = "https://a.example.test";
                  audience = "x";
                  bound_subject = ["repo:*"];
                  rules = [{scopes = ["read"];}];
                };
              };
            }
          ];
        }
      ];
      "every rule is an object with scopes" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.mesh.tls.caSecret = secret "ca";
              idr.nix-grpc-store = {
                tls.mesh.enable = true;
                oidc.providers.a = {
                  issuer = "https://a.example.test";
                  audience = "x";
                  rules = [{pins = ["release-*"];}];
                };
              };
            }
          ];
        }
      ];
      "scopes are read, write or admin" = unreadableRule;
      "bound_subject is a list of strings" = unreadableRule;
      "backend.daemon names a nix-daemon of idr's" = [
        {
          system.services.ci = nixDaemon "999999999999" {};
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.nix-grpc-store = {
                networkTrust = true;
                backend.daemon = "ci";
                proxySocket = "/run/custom-nix/socket";
              };
            }
          ];
        }
      ];
      "client-key must not be in the Nix store" = [
        {
          idr.nix-grpc-store.client = {
            enable = true;
            profiles.p = {
              address = "store.example.test:50051";
              parameters = {
                client-cert = "/var/lib/ci/client.crt";
                client-key = pkgs.writeText "key" "";
              };
            };
          };
        }
      ];
      "token-file must not be in the Nix store" = [
        {
          idr.nix-grpc-store.client = {
            enable = true;
            profiles.literal = {
              address = "store.example.test:50051";
              parameters.token-file = ./idp.py;
            };
          };
        }
      ];
      "tls.clientSpiffeBundlesFile exclude each other" = [
        {
          system.services.g = {
            imports = [top.self.modules.service.nix-grpc-store-farm];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.tls.caSecret = secret "ca";
            idr.nix-grpc-store-farm.f = {
              scheduler.id = "aaaaaaaaaaaa";
              systems = ["x86_64-linux"];
              listeners.f = {
                port = 50051;
                tls = {
                  clientCaFile = clientCa;
                  clientSpiffeBundlesFile = "/run/idr-mesh/trust/spiffe.json";
                };
              };
            };
          };
        }
      ];
      "tunnel.spiffeId must not be of one of the mesh's" = [
        {
          system.services.g = {
            imports = [top.self.modules.service.nix-grpc-store-farm];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.tls.caSecret = secret "ca";
            idr.nix-grpc-store-farm.f = {
              scheduler.id = "aaaaaaaaaaaa";
              systems = ["x86_64-linux"];
              tunnel.spiffeId = "spiffe://aaaaaaaaaaaa.mesh/";
            };
          };
        }
      ];
      "have the same issuer and audience" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.mesh.tls.caSecret = secret "ca";
              idr.nix-grpc-store = {
                tls.mesh.enable = true;
                oidc.providers = lib.genAttrs ["a" "b"] (_: {
                  issuer = "https://a.example.test";
                  audience = "x";
                  rules = [];
                });
              };
            }
          ];
        }
      ];
      "which idr's options set" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.nix-grpc-store = {
                networkTrust = true;
                extraFlags = ["--idle-timeout=60"];
              };
            }
          ];
        }
      ];
      "a farm's member has the mesh's certificate" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.envoy.gateways.farm = {
                id = "cccccccccccc";
                psk = {
                  exec = "printf psk";
                  secrets = {};
                };
              };
              idr.nix-grpc-store = {
                tls.certFile = secret "c";
                tls.keyFile = secret "k";
                farm.gateway = "farm";
                niks3 = {
                  url = "https://niks3.example.test";
                  cacheUrl = "https://cache.example.test";
                  publicKeys = ["k:A"];
                };
              };
            }
          ];
        }
      ];
      # Without mesh certificates among the farm's own, a client's
      # certificate would reach no node.
      "need tls.mesh.enable on the farm's nodes" = [
        {
          system.services.g = {
            imports = [
              top.self.modules.service.envoy
              plain.system.services.node.idr.nix-grpc-store.farm.module
            ];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.peers.bbbbbbbbbbbb.psk = {
              exec = "printf psk";
              secrets = {};
            };
            idr.nix-grpc-store-farm.main = {
              listeners.clients = {
                port = 50051;
                tls = {
                  certFile = secret "farm-cert";
                  keyFile = secret "farm-key";
                  clientCaFile = clientCa;
                };
              };
            };
          };
        }
      ];
      "enabled accessRules need distinct priorities" = [
        {
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.nix-grpc-store.accessRules = {
              ci = {
                priority = 10;
                cn = "ci-*";
                role = "trusted";
              };
              others = {
                priority = 10;
                cn = "*";
                role = "read-only";
              };
            };
          };
        }
      ];
      "disabling every access rule" = [
        {
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.nix-grpc-store.accessRules.ci.enable = false;
          };
        }
      ];
      "accessRules and anonymousRole have no place there" = [
        {
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.mesh.tls.caSecret = lib.mkForce null;
            idr.nix-grpc-store = {
              tls.mesh.enable = lib.mkForce false;
              oidc = tokens;
              anonymousRole = "read-only";
            };
          };
        }
      ];
      "Local inbound grants from jobs bypass its gateway" = [
        {
          idr.network.namespaces.jobs = {};
          idr.network.namespaces.s.links.jobs.inbound.grpc = {
            proto = "tcp";
            port = 50051;
          };
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.mesh.tls.caSecret = lib.mkForce null;
            idr.nix-grpc-store = {
              tls.mesh.enable = lib.mkForce false;
              oidc = tokens;
            };
          };
        }
      ];
      "so only its gateway may reach its port" = [
        {
          system.services.s = memberOf "aaaaaaaaaaaa" ["builder" "scheduler"] {
            idr.mesh.tls.caSecret = lib.mkForce null;
            idr.mesh.peers.bbbbbbbbbbbb = {
              psk = {
                exec = "printf psk";
                secrets = {};
              };
              inbound.grpc = {
                proto = "tcp";
                port = 50051;
              };
            };
            idr.nix-grpc-store = {
              tls.mesh.enable = lib.mkForce false;
              oidc = tokens;
            };
          };
        }
      ];
      # A builder's service whose rules differ from the scheduler's.
      "tell their callers apart differently" = [
        {
          system.services.g = {
            imports = [
              top.self.modules.service.envoy
              combined.system.services.node.idr.nix-grpc-store.farm.module
              (machine [
                {
                  system.services.worker = memberOf "bbbbbbbbbbbb" ["builder"] {
                    idr.nix-grpc-store.accessRules = {
                      ci = {
                        priority = 10;
                        cn = "ci-*";
                        role = "trusted";
                      };
                    };
                  };
                }
              ]).system.services.worker.idr.nix-grpc-store.farm.module
            ];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.tls.caSecret = secret "ca";
          };
        }
      ];
      "a builder without the scheduler role needs" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.nix-grpc-store = {
                networkTrust = true;
                roles = ["builder"];
              };
            }
          ];
        }
      ];
      "which is no service of this machine with modules.service.nix-daemon" = [
        {
          # A service, but none of a nix-daemon.
          system.services.other = {
            process.argv = ["/bin/true"];
          };
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.nix-grpc-store = {
                networkTrust = true;
                backend.daemon = "other";
              };
            }
          ];
        }
      ];
      "which IDR sets" = [
        {
          system.services.d = nixDaemon "999999999999" {
            idr.nix-daemon.settings.trusted-users = ["alice"];
          };
        }
      ];
      "nixd-tools-clients" = [
        {
          system.services.tools = nixDaemon "333333333333" {};
          system.services.tools-clients = nixDaemon "444444444444" {};
        }
      ];
      "Nix daemon build ID slot 55 for builder-2, builder-7" = [
        {
          system.services.builder-2 = nixDaemon "aaaaaaaaaaa2" {};
          system.services.builder-7 = nixDaemon "aaaaaaaaaaa7" {};
        }
      ];
      "Nix daemon build ID slot 150" = [
        {system.services.d = nixDaemon "999999999999" {idr.nix-daemon.idSlot = 150;};}
      ];
      "Nix daemon build ID slot 37" = [
        {
          idr.nix-daemon.buildSlots = 512;
          system.services.d = nixDaemon "999999999999" {idr.nix-daemon.idSlot = 37;};
        }
      ];
      "must be at least max-jobs (9) of d" = [
        {
          idr.nix-daemon.buildSlots = 8;
          system.services.d = nixDaemon "999999999999" {idr.nix-daemon.settings.max-jobs = 9;};
        }
      ];
      "must be at least max-jobs (16) of d" = [
        {
          idr.nix-daemon.buildSlots = 8;
          nix.settings.max-jobs = 16;
          system.services.d = nixDaemon "999999999999" {};
        }
      ];
      "share a root" = [
        {
          system.services = lib.genAttrs ["d" "e"] (name:
            nixDaemon (builtins.substring 0 12 (builtins.hashString "sha256" name)) {
              idr.nix-daemon.root = "/srv/builds";
            });
        }
      ];
      "not an absolute path" = [{system.services.d = nixDaemon "999999999999" {idr.nix-daemon.root = "srv/builds";};}];
      "root is in the Nix store" = [{system.services.d = nixDaemon "999999999999" {idr.nix-daemon.root = "${builtins.storeDir}/builds";};}];
      "root is inside /nix/var/nix," = [{system.services.d = nixDaemon "999999999999" {idr.nix-daemon.root = "/nix/var/nix/builds";};}];
      "forwardProxy names a grant of the egress gateway, which needs egress" = [
        {
          system.services.d = nixDaemon "999999999999" {
            idr.nix-daemon.forwardProxy = "downloads";
          };
        }
      ];
      "give each a maxJobs" = shared null;
      "tls.keyFile would be in the Nix store" = [
        {
          system.services.s = store [
            {
              idr.mesh.id = "555555555555";
              idr.nix-grpc-store = {
                tls.certFile = pkgs.writeText "cert" "";
                tls.keyFile = pkgs.writeText "key" "";
                tls.clientCaFile = clientCa;
              };
            }
          ];
        }
      ];
      # A member that the scheduler's own rules do not admit.
      "which farm.members lacks" = [
        {
          system.services.g = {
            imports = [
              top.self.modules.service.envoy
              combined.system.services.node.idr.nix-grpc-store.farm.module
            ];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.tls.caSecret = secret "ca";
            idr.nix-grpc-store-farm.main.members = ["eeeeeeeeeeee"];
          };
        }
      ];
      # A builder of a system that the gateway does not balance.
      "calls reach this builder by its system" = [
        {
          system.services.g = {
            imports = [
              top.self.modules.service.envoy
              combined.system.services.node.idr.nix-grpc-store.farm.module
            ];
            idr.mesh.id = "cccccccccccc";
            idr.mesh.tls.caSecret = secret "ca";
            idr.nix-grpc-store-farm.main.systems = lib.mkForce ["riscv64-linux"];
          };
        }
      ];
      "listeners.ci.publish requires" = incompleteFarm;
      "tunnel.port requires" = incompleteFarm;
      "tunnel.port needs" = incompleteFarm;
      "niks3.cacheCredentials make the netrcFile" = cacheReader {
        cacheUrl = "https://cache.example.test";
        netrcFile = secret "netrc";
      };
      "niks3.cacheCredentials are for the host of niks3.cacheUrl" = cacheReader {cacheUrl = "s3://cache";};
    };
    refusals = lib.mapAttrsToList (words: modules: let
      config =
        if lib.isList modules
        then machine modules
        else modules;
      messages = failing config;
    in
      lib.assertMsg (lib.any (lib.hasInfix words) messages) "Nothing refused \"${words}\"; the failing assertions were: ${builtins.toJSON messages}")
    refused;

    expectations = [
      (let
        endpoint = standalone.system.services.store.idr.telemetry.metrics.nix-grpc-store;
      in
        endpoint.format == "prometheus" && endpoint.tcp.address == "::1" && endpoint.tcp.port == 9464 && endpoint.file == null)
      (lib.assertMsg (let
        rules = service:
          lib.mapAttrs (_: group: lib.attrNames group.rules)
          (lib.filterAttrs (name: _: lib.hasPrefix "idr-nix-grpc-store" name) service.idr.telemetry.alerts);
        builderGroup.idr-nix-grpc-store-builder = ["IdrNixGrpcBuilderUnavailable"];
        cacheGroup.idr-nix-grpc-store-cache = ["IdrNixGrpcPublishFailed"];
        schedulerGroup.idr-nix-grpc-store-scheduler = ["IdrNixGrpcBuildUnplaceable"];
        farmGroup.idr-nix-grpc-store-farm-cccccccccccc-other = ["IdrNixGrpcFarmSchedulerMissing"];
      in
        rules standalone.system.services.store
        == builderGroup // cacheGroup // schedulerGroup
        && rules sharing.system.services.first == builderGroup // schedulerGroup
        && rules worker.system.services.worker == builderGroup // cacheGroup
        && rules scheduler.system.services.sched == schedulerGroup // farmGroup
        && rules combined.system.services.node == {}) "alerts: with metrics, each role declares a group of its own, a builder with a cache and a farm's scheduler another, and without metrics there is none")
      (lib.assertMsg (scheduler.system.services.sched.idr.telemetry.labels
        == {idr_nix_grpc_farm = "cccccccccccc:other";}
        && lib.all (service: service.idr.telemetry.labels == {}) [
          standalone.system.services.store
          worker.system.services.worker
          combined.system.services.node
        ]) "telemetry: only a farm's scheduler with metrics has the farm's label")
      (lib.assertMsg (failing standalone == []) "standalone: ${builtins.toJSON (failing standalone)}")
      (lib.assertMsg (let
        reader = machine (cacheReader {cacheUrl = "https://cache.example.test";});
      in
        reader.nix.settings.netrc-file == reader.system.services.s.idr.secrets.niks3-netrc.path) "cacheCredentials: the machine's nix-daemon reads the netrc file made from them")
      # The hosts that a store knows go through its egress, but for the
      # issuers that the mesh serves, by a peer's names or a mesh name; the
      # egress listens on their ports, and reads the server name where two
      # share one.
      (let
        psk = {
          exec = "printf psk";
          secrets = {};
        };
        client = machine [
          {
            system.services.s = store [
              {
                idr.mesh.id = "888888888888";
                idr.mesh.peers."aaaaaaaaaaaa" = {
                  inherit psk;
                  names = ["*.inner.example.test"];
                };
                idr.envoy.gateways.outbound = {
                  id = "999999999999";
                  inherit psk;
                };
                idr.nix-grpc-store = {
                  egress = "outbound";
                  oidc.providers =
                    lib.mapAttrs (_: issuer: {
                      inherit issuer;
                      audience = "x";
                    }) {
                      a = "https://auth.example.test";
                      b = "https://id.inner.example.test";
                      c = "https://aaaaaaaaaaaa.mesh";
                    }
                    # Its keys come from jwks_url, so its issuer is never
                    # called.
                    // {
                      d = {
                        issuer = "https://login.example.test";
                        jwks_url = "https://keys.example.test/jwks.json";
                        audience = "y";
                      };
                    };
                  niks3 = {
                    url = "https://niks3.example.test";
                    cacheUrl = "http://cache.example.test:5752";
                  };
                };
              }
            ];
          }
        ];
        gateway = machine [
          {
            system.services.egress = {
              imports = [
                top.self.modules.service.envoy
                client.system.services.s.idr.envoy.gateways.outbound.module
              ];
              idr.mesh.id = "999999999999";
              idr.network.dns.upstream = "physical";
            };
          }
        ];
        hosts = client.system.services.s.idr.envoy.gateways.outbound.egress.hosts;
        listeners = lib.listToAttrs (map (listener: lib.nameValuePair listener.name listener) gateway.system.services.egress.idr.envoy.resources.listeners);
      in
        lib.assertMsg (
          lib.sort lib.lessThan hosts
          == ["auth.example.test:443" "cache.example.test:5752" "keys.example.test:443" "niks3.example.test:443"]
          && listeners.egress-443.listener_filters or [] != []
          && !(listeners.egress-5752 ? listener_filters)
          && failing gateway == []
        ) "egress: hosts ${builtins.toJSON hosts}, listeners ${builtins.toJSON (lib.attrNames listeners)}, failing ${builtins.toJSON (failing gateway)}")
      (lib.assertMsg (standalone.system.services.store.idr.nix-grpc-store.endpoints.probe == "127.0.0.1:50051") "standalone: a listener on IPv4 alone is probed there")
      (lib.assertMsg (lib.elem "nix-grpc-store" standalone.nix.settings.extra-trusted-users && lib.elem "*" standalone.nix.settings.allowed-users) "standalone: the builder is a trusted user of the machine's daemon, whose other users stay admitted")
      # One build machine per system, with the system's routing in place of
      # the profile's.
      (lib.assertMsg (map (m: m.system) standalone.nix.buildMachines
        == ["x86_64-linux" "aarch64-linux"]
        && lib.all (m: m.protocol == null && lib.hasInfix "system=${m.system}" m.hostName && lib.length (lib.splitString "system=" m.hostName) == 2) standalone.nix.buildMachines) "client: build machines ${builtins.toJSON standalone.nix.buildMachines}")
      # What nix-grpc-daemon takes silently is said.
      (lib.assertMsg (let
        warned = machine [
          {
            system.services.s = store [
              {
                idr.mesh.id = "555555555555";
                idr.mesh.tls.caSecret = secret "ca";
                idr.nix-grpc-store = {
                  tls.mesh.enable = true;
                  oidc.providers.a = {
                    issuer = "https://a.example.test";
                    audience = "x";
                    rules = [
                      {
                        bound_subject = ["alice"];
                        bound_claims.sub = ["bob"];
                        scopes = ["admin"];
                      }
                      # A misspelt condition is none.
                      {
                        bound_claim.repository = ["example/app"];
                        scopes = ["read"];
                      }
                    ];
                  };
                };
              }
            ];
          }
        ];
      in
        failing warned
        == []
        && lib.any (lib.hasInfix "keeps only bound_subject") warned.warnings
        && lib.any (lib.hasInfix "a rule has no bound_subject or bound_claims") warned.warnings) "oidc: bound_subject beside bound_claims.sub, and a rule without conditions")
      (lib.assertMsg (failing sharing == []) "sharing: ${builtins.toJSON (failing sharing)}")
      (lib.assertMsg (let
        conf = sharing.system.services.ci.configData."nix.conf".text;
        cacheSettings = lib.filter (line: builtins.match "(extra-)?(substituters|trusted-public-keys) =.*" line != null) (lib.splitString "\n" conf);
      in
        cacheSettings
        == [
          "substituters = "
          "trusted-public-keys = local-cache.example.test-1:AAAA"
          "extra-substituters = https://corp-cache.example.test https://cache.example.test"
          "extra-trusted-public-keys = corp-cache.example.test-1:AAAA cache.example.test-1:AAAA"
        ]) "sharing: configured substituters and keys coexist with the farm cache")
      # A daemon is trusted only for a workload that needs it, each
      # daemon's builds have IDs of their own, and the machine's hooks and
      # signing keys, which are root's, are none of its.
      (lib.assertMsg (let
        lines = name: lib.splitString "\n" sharing.system.services.${name}.configData."nix.conf".text;
        ranges = map (user: lib.head sharing.users.users.${user}.subUidRanges) ["nixd-ci" "nixd-reads"];
        first = lib.elemAt ranges 0;
      in
        lib.elem "trusted-users = *" (lines "ci")
        && lib.elem "trusted-users = " (lines "reads")
        && lib.elem "start-id = ${toString first.startUid}" (lines "ci")
        && lib.elem "post-build-hook = " (lines "reads")
        && lib.elem "secret-key-files = " (lines "reads")
        && lib.last (lib.filter (lib.hasPrefix "secret-key-files =") (lines "ci")) == "secret-key-files = /var/lib/nix-ci/signing-key") "sharing: trust, IDs and root's settings of the nix-daemons")
      # Each daemon's builds have IDs of their own, after the range of the
      # machine's nix-daemon and below 2^31, which stay when another daemon
      # comes; a long name keeps a readable part; a root of its own; and two
      # values of a setting that holds one conflict.
      (let
        daemonsOf = names: extra:
          machine ([
              {
                system.services = lib.genAttrs names (name: nixDaemon (builtins.substring 0 12 (builtins.hashString "sha256" name)) {});
              }
            ]
            ++ extra);
        long = "a-much-longer-service-name-for-builds";
        two = daemonsOf ["ci" "reads"] [];
        three = daemonsOf ["ci" "reads" long] [];
        old = daemonsOf ["builder-7"] [];
        resolved = daemonsOf ["builder-2" "builder-7"] [{system.services.builder-2.idr.nix-daemon.idSlot = 0;}];
        retired = daemonsOf ["builder-2"] [{system.services.builder-2.idr.nix-daemon.idSlot = 0;}];
        large = daemonsOf ["ci" "reads"] [
          {
            idr.nix-daemon.buildSlots = 512;
            system.services.ci.idr.nix-daemon.idSlot = 0;
            system.services.reads.idr.nix-daemon.idSlot = 36;
          }
        ];
        small = daemonsOf ["ci"] [
          {
            nix.settings.max-jobs = 16;
            idr.nix-daemon.buildSlots = 8;
            system.services.ci.idr.nix-daemon.settings.max-jobs = 8;
          }
        ];
        moved = daemonsOf ["ci" "reads"] [
          {
            nix.settings = {
              start-id = 1000000000;
              id-count = 65536;
            };
          }
        ];
        rooted = daemonsOf ["ci"] [{system.services.ci.idr.nix-daemon.root = "/srv/builds";}];
        conflicting = daemonsOf ["ci"] [{system.services.ci.idr.nix-daemon.settings.build-dir = lib.mkMerge ["/a" "/b"];}];
        account = config: name: config.users.users.${config.system.services.${name}.idr.nix-daemon.user};
        range = config: name: lib.head (account config name).subUidRanges;
        ids = config: name: {inherit (account config name) subUidRanges subGidRanges;};
        ranges = config: names: map (range config) names;
        within = base: rs: lib.all (r: r.startUid >= base && r.startUid + r.count <= 2147352576) rs;
        disjoint = rs: lib.allUnique rs && lib.all (a: lib.all (b: a == b || a.startUid + a.count <= b.startUid || b.startUid + b.count <= a.startUid) rs) rs;
        named = three.system.services.${long}.idr.nix-daemon;
        unitOf = config: config.systemd.services.ci.serviceConfig;
      in
        lib.assertMsg (
          failing two
          ++ failing three
          ++ failing resolved
          ++ failing large
          ++ failing small
          ++ failing moved
          ++ failing rooted
          == []
          && two.idr.nix-daemon.buildSlots == 128
          && two.system.preSwitchChecks ? idr-nix-build-slots
          && !(small.system.preSwitchChecks ? idr-nix-build-slots)
          && (range small "ci").count == 8 * 65536
          && (range large "ci").startUid == 832 * 1024 * 1024 + 128 * 65536
          && (range large "reads").startUid == (range large "ci").startUid + 36 * 512 * 65536
          && lib.all (r: r.count == 512 * 65536) (ranges large ["ci" "reads"])
          && (lib.head (account large "ci").subGidRanges).count == 512 * 65536
          && lib.hasInfix "id-count = 33554432\n" large.system.services.ci.configData."nix.conf".text
          && lib.elem "33554432" large.system.services.ci.process.argv
          && within (832 * 1024 * 1024 + 128 * 65536) (ranges three ["ci" "reads" long])
          && disjoint (ranges three ["ci" "reads" long])
          && ranges two ["ci" "reads"] == ranges three ["ci" "reads"]
          && disjoint (ranges resolved ["builder-2" "builder-7"])
          && ids old "builder-7" == ids resolved "builder-7"
          && ids resolved "builder-2" == ids retired "builder-2"
          && within (1000000000 + 65536) (ranges moved ["ci" "reads"])
          && lib.all (r: r.count == 65536) (ranges moved ["ci" "reads"])
          && disjoint (ranges moved ["ci" "reads"])
          && lib.hasPrefix "nixd-a-much-lo-" named.user
          && lib.stringLength named.group <= 31
          && rooted.system.services.ci.idr.nix-daemon.store == "unix:///run/nix-daemons/ci/socket?root=/srv/builds"
          && lib.elem "d /srv/builds/nix/store 1775 nixd-ci nixd-ci -" rooted.systemd.tmpfiles.rules
          && lib.elem "/srv/builds" (lib.toList rooted.systemd.services.ci.unitConfig.RequiresMountsFor)
          && lib.elem "/srv/builds" (unitOf rooted).ReadWritePaths
          && !(builtins.tryEval conflicting.system.services.ci.configData."nix.conf".text).success
        ) "nix-daemon: IDs ${builtins.toJSON {
          two = ranges two ["ci" "reads"];
          three = ranges three ["ci" "reads" long];
          moved = ranges moved ["ci" "reads"];
        }}, user ${named.user}, failing ${builtins.toJSON (failing two ++ failing three ++ failing moved ++ failing rooted)}")
      # A builder behind a nix-daemon of its own, which reaches its caches by
      # the static egress, but for one that a peer keeps in the mesh, and
      # downloads by the forward proxy; it trusts its clients and reads the
      # cache's credentials by its own group. The workload joins its clients
      # and reaches its store with its root.
      (let
        farmNode = machine [
          {
            system.services.builds = nixDaemon "f2f2f2f2f2f2" {
              idr.mesh.peers."aaaaaaaaaaaa" = {
                inherit psk;
                names = ["mirror.inner.example.test"];
              };
              idr.envoy.gateways.outbound = {
                id = "e2e2e2e2e2e2";
                inherit psk;
                egress.forwardProxies.downloads.allowPublic = true;
              };
              idr.nix-daemon = {
                egress = "outbound";
                forwardProxy = "downloads";
                settings.extra-substituters = ["https://mirror.inner.example.test" "s3://bucket"];
              };
            };
            system.services.node = store [
              {
                idr.mesh.id = "f1f1f1f1f1f1";
                idr.nix-grpc-store = {
                  networkTrust = true;
                  backend.daemon = "builds";
                  niks3 = {
                    url = "https://niks3.example.test";
                    cacheUrl = "https://cache.example.test";
                    publicKeys = ["cache.example.test-1:AAAA"];
                    cacheCredentials.password = psk;
                  };
                };
              }
            ];
          }
        ];
        builds = farmNode.system.services.builds;
        daemon = builds.idr.nix-daemon;
        conf = lib.splitString "\n" builds.configData."nix.conf".text;
        unit = farmNode.systemd.services.builds;
        node = farmNode.systemd.services.node;
        egress = machine [
          {
            system.services.egress = {
              imports = [
                top.self.modules.service.envoy
                builds.idr.envoy.gateways.outbound.module
              ];
              idr.mesh.id = "e2e2e2e2e2e2";
              idr.forwardProxy.enable = true;
            };
            networking.nameservers = ["192.0.2.53"];
          }
        ];
        workloads = builtins.fromJSON (builtins.unsafeDiscardStringContext farmNode.environment.etc."nix-grpc-store/workloads.json".text);
        hosts = lib.sort lib.lessThan builds.idr.envoy.gateways.outbound.egress.hosts;
      in
        lib.assertMsg (
          failing farmNode
          ++ failing egress
          == []
          && hosts == ["cache.example.test:443" "cache.nixos.org:443"]
          && lib.elem "trusted-users = *" conf
          && lib.elem "netrc-file = ${builds.idr.secrets.netrc.path}" conf
          && builds.idr.secrets.netrc.group == daemon.user
          && unit.environment.https_proxy == "http://e2e2e2e2e2e2.mesh:3128"
          && lib.all (name: lib.elem name (lib.splitString "," unit.environment.no_proxy)) ["cache.example.test" "cache.nixos.org" "mirror.inner.example.test" ".mesh"]
          && !builds.idr.envoy.gateways.outbound.egress.forwardProxies.downloads.tls
          && unit.serviceConfig.User == daemon.user
          && farmNode.systemd.sockets.builds.socketConfig.SocketGroup == daemon.group
          && daemon.group != daemon.user
          && lib.elem daemon.group node.serviceConfig.SupplementaryGroups
          && node.environment.NIX_REMOTE == daemon.store
          # Its own netrc file, which the daemon is not told of.
          && node.environment.NIX_CONF_DIR == dirOf farmNode.system.services.node.configData."nix.conf".path
          && lib.hasPrefix "include ${daemon.nixConfDir}/nix.conf\n" farmNode.system.services.node.configData."nix.conf".text
          && !(node.environment ? NIX_CONFIG)
          && lib.elem "builds.socket" node.wants
          && workloads.node.logs == "${daemon.root}/nix/var/log/nix"
          && workloads.node.store == daemon.store
          && !(farmNode.nix.settings ? extra-trusted-users)
        ) "nix-daemon: failing ${builtins.toJSON (failing farmNode ++ failing egress)}, hosts ${builtins.toJSON hosts}, conf ${builtins.toJSON conf}, environment ${builtins.toJSON unit.environment}")
      # The farm.
      (lib.assertMsg (failing combined ++ failing worker ++ failing scheduler ++ failing gateway == []) "farm: ${builtins.toJSON (failing combined ++ failing worker ++ failing scheduler ++ failing gateway)}")
      # What the two sides must agree on reaches the gateway from the
      # nodes' modules: the scheduler's service of the node with that role,
      # with the farm's domains and systems, every member, and the tunnelled
      # builders' names.
      (lib.assertMsg (balancer.domains
        == ["farm.example.test"]
        && balancer.systems == ["x86_64-linux" "aarch64-linux"]
        && balancer.scheduler
        == {
          id = "aaaaaaaaaaaa";
          port = 50055;
        }
        && balancer.members == ["aaaaaaaaaaaa" "bbbbbbbbbbbb"]
        && balancer.tunnel.names == ["worker-*"]
        && balancer.tunnel.spiffeId == "spiffe://tunnel.example.test/farm/worker/"
        && lib.all (id: gateway.system.services.farm-gateway.idr.mesh.peers.${id}.trust == ["ca"]) ["aaaaaaaaaaaa" "bbbbbbbbbbbb"]) "gateway: what the nodes' modules give ${builtins.toJSON {inherit (balancer) scheduler members;}}")
      # Whatever reaches or takes the nodes verifies their SPIFFE IDs, the
      # scheduler's cluster only the candidates'.
      (lib.assertMsg (lib.all (cluster: verifiesNodes cluster.transport_socket.typed_config 1) (lib.filter (c: c.name == "nix-grpc-main-sched") bootstrap.static_resources.clusters)) "gateway: the scheduler's cluster verifies the candidates")
      (lib.assertMsg (lib.all (cluster: verifiesNodes cluster.transport_socket.typed_config 2) (lib.filter (c: lib.elem c.name ["nix-grpc-main-x86_64-linux" "nix-grpc-main-aarch64-linux"]) (resources "clusters"))) "gateway: the builders' clusters verify the nodes")
      (lib.assertMsg (lib.all (listener: verifiesNodes (lib.head listener.filter_chains).transport_socket.typed_config 2) (lib.filter (l: l.name == "nix-grpc-main-nodes") (resources "listeners"))) "gateway: the nodes' listener verifies the nodes")
      # The balancer refuses clients that claim a tunnelled builder's name;
      # with SPIFFE clients, also those that claim its own or a member's
      # identity.
      (lib.assertMsg (let
        first = lib.head (routesOf "nix-grpc-main-clients");
        claims = value: builtins.match (lib.head first.match.headers).string_match.safe_regex.regex value != null;
      in
        first.direct_response.status
        == 403
        && claims ''By=spiffe://x;Hash=00;Subject="O=a,CN=worker-7";URI=''
        && !(claims ''Hash=00;Subject="CN=ci-1";URI='')
        # Past an escaped comma, and with a backslash before a character,
        # which stands for the character, as the nodes read the name.
        && claims ''Hash=00;Subject="CN=worker-a\,b,O=x";URI=''
        && claims ''Hash=00;Subject="CN=w\orker-7";URI=''
        && !(claims ''Hash=00;Subject="CN=ci-1,O=worker-x";URI='')) "gateway: clients with a builder's name ${builtins.toJSON (lib.take 2 (routesOf "nix-grpc-main-clients"))}")
      (lib.assertMsg (let
        routes = routesOf "nix-grpc-main-clients";
        refused = map (route: (lib.head route.match.headers).string_match.safe_regex.regex) (lib.filter (route: route ? direct_response && route.direct_response.status == 403) routes);
        claims = id: lib.any (regex: builtins.match regex "Hash=00;Subject=\"\";URI=${id}" != null) refused;
      in
        claims "spiffe://cccccccccccc.mesh/nix-grpc-gateway"
        && claims "spiffe://aaaaaaaaaaaa.mesh/nix-grpc-store"
        && claims "spiffe://bbbbbbbbbbbb.mesh/nix-grpc-store"
        && !(claims "spiffe://eeeeeeeeeeee.mesh/ci")
        && claims "\"spiffe://bbbbbbbbbbbb.mesh/nix-grpc-store\"") "gateway: SPIFFE clients")
      # Only tunnelled builders register through the tunnels' nodes listener.
      (lib.assertMsg (let
        routes = routesOf "nix-grpc-main-tunnel-nodes";
        # The first route that takes the header, as Envoy picks it.
        admits = value: let
          taking = lib.filter (route: route.match ? headers && builtins.match (lib.head route.match.headers).string_match.safe_regex.regex value != null) routes;
        in
          taking != [] && (lib.head taking) ? route;
      in
        admits ''Hash=00;Subject="CN=worker-3";URI=''
        && admits ''Hash=00;Subject="O=tunnel";URI=spiffe://tunnel.example.test/farm/worker/remote-1''
        && !(admits ''Hash=00;Subject="CN=ci-1";URI='')
        && !(admits ''Hash=00;Subject="O=tunnel";URI=spiffe://tunnel.example.test/farm/remote-1'')
        # A common name decides, as for a tunnel, which takes it only as the
        # subject's first entry.
        && !(admits ''Hash=00;Subject="O=tunnel,CN=stranger";URI=spiffe://tunnel.example.test/farm/worker/remote-1'')
        && !(admits ''Hash=00;Subject="O=tunnel,CN=worker-3";URI='')
        && (lib.last routes).direct_response.status == 404) "gateway: who registers through the tunnels' nodes listener")
      # Without mesh certificates, a node takes a call without a token for
      # one of the farm's own: under the farm's domains, every route that
      # forwards a client's call asks for one, and what meets none of them
      # is refused. The mesh services' listener asks for none, and takes
      # only their connections.
      (lib.assertMsg (failing plain ++ failing plainGateway == []) "plain farm: ${builtins.toJSON (failing plain ++ failing plainGateway)}")
      (lib.assertMsg (let
        routes = plainRoutes "nix-grpc-main-clients";
        forwarding = lib.filter (route: route ? route) routes;
        asks = route: lib.any (header: header.name == "authorization" && !(header.invert_match or false) && builtins.match header.string_match.safe_regex.regex "Bearer abc.def-_~+/==" != null && builtins.match header.string_match.safe_regex.regex "Bearer a,Basic b" == null) (route.match.headers or []);
      in
        forwarding
        != []
        && lib.all asks forwarding
        && (lib.last routes).direct_response.status == 401
        && lib.any (route: route ? route) (plainRoutes "nix-grpc-main-mesh-clients")
        && !(lib.any asks (plainRoutes "nix-grpc-main-mesh-clients"))
        && lib.elem {
          proto = "tcp";
          port = 50061;
        }
        plainGateway.system.services.farm-gateway.idr.mesh.peers.bbbbbbbbbbbb.activeInbound) "plain farm: clients' routes ${builtins.toJSON (plainRoutes "nix-grpc-main-clients")}")
      # A second farm beside the first, with resources and a port of its own.
      (lib.assertMsg (let
        nodes = lib.filter (listener: listener.name == "nix-grpc-other-nodes") (resources "listeners");
      in
        lib.length nodes
        == 1
        && (lib.head nodes).address.socket_address.port_value == 50062
        && lib.any (cluster: cluster.name == "nix-grpc-other-sched") bootstrap.static_resources.clusters
        && lib.any (cluster: cluster.name == "nix-grpc-other-${system}") (resources "clusters")
        && lib.any (route: route ? route) (routesIn envoyFiles "nix-grpc-other-clients")
        && lib.elem {
          proto = "tcp";
          port = 50062;
        }
        gateway.system.services.farm-gateway.idr.mesh.peers.dddddddddddd.activeInbound) "gateway: a second farm")
      (lib.assertMsg (lib.mapAttrs (_: publication: publication.sources) gateway.system.services.farm-gateway.idr.network.links.physical.publish
        == {
          nix-grpc-main-client-clients = balancer.listeners.clients.sources;
          nix-grpc-main-client-token = top.idr-lib.allNetworks;
          nix-grpc-main-tunnels = balancer.tunnel.sources;
          nix-grpc-main-tunnel-nodes = balancer.tunnel.sources;
        }) "gateway: publish each client port and both builder ports to their declared sources")
      (lib.assertMsg (let
        names = map (listener: listener.name) (resources "listeners");
      in
        lib.elem "nix-grpc-main-client-spiffe" names
        && !(lib.elem "nix-grpc-main-client-withdrawn" names)) "gateway: after withdrawal the shared egress keeps the listener that still has mesh clients")
      (lib.assertMsg (lib.all (port:
        lib.elem {
          proto = "tcp";
          inherit port;
        }
        gateway.system.services.farm-gateway.idr.mesh.peers.bbbbbbbbbbbb.activeInbound)
      [50443 50071]) "gateway: mesh clients reach both published and private listeners")
    ];

    alertVerifications = map (config: lib.findFirst (check: check.name == "idr-telemetry-alerts-promql") null config.system.checks) [standalone scheduler];

    # Envoy reads the balancer's configuration as the machine gives it,
    # with stand-ins for the mesh's certificate and bundle and the secrets.
    envoyValidation =
      pkgs.runCommand "nix-grpc-store-gateway-envoy" {
        nativeBuildInputs = [pkgs.openssl pkgs.gnused];
      } ''
        mkdir -p tls trust sds
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=ca -days 2 -keyout ca.key -out ca.pem 2>/dev/null
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/O=idr mesh" -keyout tls/envoy.key -out gateway.csr 2>/dev/null
        printf 'subjectAltName=DNS:cccccccccccc.mesh,URI:spiffe://cccccccccccc.mesh/nix-grpc-gateway\n' > extensions
        openssl x509 -req -in gateway.csr -CA ca.pem -CAkey ca.key -days 1 -extfile extensions -out tls/envoy.pem 2>/dev/null
        cat tls/envoy.pem tls/envoy.key > combined.pem
        der=$(openssl x509 -in ca.pem -outform der | base64 -w0)
        printf '{"trust_domains":{"aaaaaaaaaaaa.mesh":{"keys":[{"kty":"EC","use":"x509-svid","x5c":["%s"]}]}}}' "$der" > trust/spiffe.json
        here=$PWD
        for file in $(grep -o '/nix/store/[a-z0-9]*-idr-envoy-mesh-[a-z0-9-]*\.json' ${envoyFiles."validate.json".source} | sort -u); do
          sed -e "s#/run/idr-mesh/tls#$here/tls#g; s#/run/idr-mesh/trust#$here/trust#g" "$file" > "sds/$(basename "$file")"
        done
        # The scheduler's cluster, the builders' and the nodes' listener verify by the bundle.
        test "$(ls sds | grep -c idr-envoy-mesh-spiffe-)" -ge 3
        sed -e "s#/run/idr-mesh/tls#$here/tls#g; s#/run/idr-mesh/trust#$here/trust#g" \
          -e "s#/nix/store/\([a-z0-9]*-idr-envoy-mesh-[a-z0-9-]*\.json\)#$here/sds/\1#g" \
          -e "s#/run/idr-envoy-farm-gateway/staged/[a-z0-9-]*#$here/combined.pem#g" \
          -e "s#${clientCa}#$here/ca.pem#g" \
          ${envoyFiles."validate.json".source} > validate.json
        ${lib.getExe top.self.packages.${system}.envoy} --mode validate -c validate.json --log-level warn 2>&1 | tee envoy.log
        grep --quiet "configuration 'validate.json' OK" envoy.log
        touch $out
      '';
  in
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      checks.nix-grpc-store-evaluation = assert lib.all lib.id (expectations ++ refusals);
        pkgs.runCommand "nix-grpc-store-evaluation" {} ''
          test -e ${envoyValidation}
          ${lib.concatMapStringsSep "\n" (check: "test -e ${check}") alertVerifications}
          touch $out
        '';
    };
}
