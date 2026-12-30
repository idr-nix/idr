# Evaluated only, but for the checks of alert groups: what a machine's
# declarations become, the mistakes that evaluation refuses, and the alert
# groups that the build refuses.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # A dashboard of the shop, on its metrics and on those of the exporter.
    shopDashboard = builtins.toFile "shop.json" (builtins.toJSON {
      title = "Shop";
      panels = [
        {
          title = "Requests";
          datasource = {
            type = "prometheus";
            uid = "\${metrics}";
          };
        }
        {
          title = "Load";
          datasource.uid = "$node";
        }
      ];
    });
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    machine = modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              # Nothing that telemetry asserts.
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              system.stateVersion = "26.11";
              networking.hostName = "telemetry-test";
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf password";
                };
              };
            }
          ]
          ++ modules;
      })
      .config;
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);
    # A value whose evaluation fails, as for a definition of the wrong type.
    throws = value: !(builtins.tryEval (builtins.deepSeq value null)).success;

    # The scheme of the handoff's addresses, which legs are named after.
    loopback = text: let
      hash = builtins.hashString "sha256" text;
      byte = index: lib.fromHexString (builtins.substring (index * 2) 2 hash);
    in "127.${toString (1 + lib.mod (byte 0) 254)}.${toString (byte 1)}.${toString (byte 2)}";
    pull = source: loopback "pull/telemetry-collector/${source}";
    push = source: loopback "push/telemetry-collector/${source}";
    shared = source: loopback "shared/${source}";
    workload = name: "/run/idr-mesh-netns/${name}/namespace";
    physical = "/run/netns/physical";

    collector = lib.modules.importApply ./collector.nix {
      inherit top;
      meshId = "7e1e00000001";
    };
    # A mesh workload, a modular service outside the mesh and a host source.
    sources = {
      system.services.shop = {
        imports = [top.self.modules.service.mesh];
        idr.mesh = {
          id = "555555555555";
          units = ["admin"];
        };
        process.argv = ["/bin/shop"];
        systemd.services.admin.serviceConfig.ExecStart = "/bin/shop-admin";
        idr.telemetry = {
          labels.team = "shop";
          metrics.app = {
            format = "prometheus";
            tcp.port = 9100;
          };
          metrics.status = {
            format = "prometheus";
            file = "/run/shop/status.prom";
          };
          logs.access = {
            format = "text";
            file = "/var/log/shop/access.log";
          };
          profiles.cpu.tcp = {
            port = 9300;
            address = "::1";
            unit = "admin";
          };
          profiles.sdk.format = "pyroscope";
          traces.spans = {};
          beyla = {
            enable = true;
            instrument = [{exe_path = "*/bin/shop";}];
          };
          dashboards = {
            overview = {
              file = shopDashboard;
              folder = "Shop";
              inputs = {
                metrics.signal = "metrics";
                node = {
                  signal = "metrics";
                  source = "exporter";
                  optional = true;
                };
              };
            };
            retired = {
              enable = false;
              file = shopDashboard;
              inputs.metrics.signal = "metrics";
            };
          };
          alerts = {
            availability = {
              interval = "30s";
              rules.ShopDown = {
                expr = ''up{source="shop"} == 0'';
                for = "5m";
                labels.severity = "page";
                annotations.summary = "The shop on {{ $labels.machine }} is down.";
              };
              rules.ShopSlow = {
                enable = false;
                expr = "shop_latency_seconds > 1";
              };
              tests = [
                {
                  interval = "1m";
                  input_series = [
                    {
                      series = ''up{source="shop", machine="m1"}'';
                      values = "0x15";
                    }
                  ];
                  alert_rule_test = [
                    {
                      eval_time = "3m";
                      alertname = "ShopDown";
                      exp_alerts = [];
                    }
                    {
                      eval_time = "10m";
                      alertname = "ShopDown";
                      exp_alerts = [
                        {
                          exp_labels = {
                            source = "shop";
                            machine = "m1";
                            severity = "page";
                          };
                          exp_annotations.summary = "The shop on m1 is down.";
                        }
                      ];
                    }
                  ];
                }
              ];
            };
            retired = {
              enable = false;
              rules.ShopGone.expr = ''absent(up{source="shop"})'';
            };
            quiet.rules.ShopQuiet = {
              enable = false;
              expr = "rate(shop_requests_total[5m]) == 0";
            };
          };
        };
      };
      system.services.plain = {
        process.argv = ["/bin/plain"];
        idr.telemetry = {
          metrics.app = {
            format = "prometheus";
            tcp = {
              port = 9101;
              path = "/stats";
              interval = "15s";
            };
          };
          logs.events = {};
          profiles.sdk.format = "pyroscope";
          alerts.errors = {
            language = "logql";
            rules.PlainErrors = {
              expr = ''sum by (machine) (count_over_time({source="plain"} |= "error" [5m])) > 0'';
              keep_firing_for = "10m";
            };
          };
        };
      };
      systemd.services.exporter.serviceConfig = {
        ExecStart = "/bin/exporter";
        NetworkNamespacePath = physical;
      };
      idr.telemetry = {
        labels.environment = "test";
        unitNamespaces."exporter.service" = physical;
        sources.exporter = {
          units = ["exporter.service" "exporter-worker@.service"];
          labels.environment = "staging";
          metrics.node = {
            format = "prometheus";
            tcp = {
              port = 9105;
              unit = "exporter.service";
            };
          };
          logs.events = {};
          logs.debug = {
            format = "text";
            file = "/var/lib/exporter/debug.log";
          };
          profiles.sdk.format = "pyroscope";
          # Not used in a shared namespace.
          pyroscope.port = 4041;
          alerts.exporter.rules.ExporterDown.expr = ''up{source="exporter"} == 0'';
        };
        sources.host = {
          labels.tier = "base";
          alerts.load.rules.HostLoad = {
            expr = "node_load1 > 64";
            for = "1h";
          };
        };
        helperUnits.shop = ["shop-cleanup.service"];
      };
    };

    collecting = machine [collector sources];
    inventory = collecting.system.services.telemetry-collector.idr.telemetry.collector.inventory;
    telemetry = name: collecting.system.services.${name}.idr.telemetry;
    legNamed = kind: source: port: let
      found = lib.filter (name: builtins.match "idr-telemetry-${kind}-${source}-${toString port}-[0-9a-f]{8}" name != null) (lib.attrNames collecting.systemd.sockets);
    in
      assert lib.length found == 1; lib.head found;
    socket = kind: source: port: collecting.systemd.sockets.${legNamed kind source port};
    proxy = kind: source: port: collecting.systemd.services.${legNamed kind source port};
    netns = name: "idr-mesh-netns@${name}.service";
    proxyd = destination: "${collecting.systemd.package}/lib/systemd/systemd-socket-proxyd ${destination}";
    legs = lib.filter (lib.hasPrefix "idr-telemetry-") (lib.attrNames collecting.systemd.sockets);
    # The unit that follows a log file, named as the declaration is.
    follower = source: name: file: "idr-telemetry-log-${source}-${name}-${builtins.substring 0 8 (builtins.hashString "sha256" (builtins.toJSON {inherit source name file;}))}";
    followers = lib.filter (lib.hasPrefix "idr-telemetry-log-") (lib.attrNames collecting.systemd.services);
    machineUnits = config: lib.filter (lib.hasPrefix "idr-telemetry-") (lib.attrNames config.systemd.services ++ lib.attrNames config.systemd.sockets);

    idle = machine [sources];
    container = machine [collector sources {boot.isContainer = true;}];
    # A service module that imports the service module, on a machine without
    # the NixOS module.
    alone =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          {
            system.services.app = {
              imports = [top.self.modules.service.telemetry];
              process.argv = ["/bin/app"];
              idr.telemetry.traces.spans = {};
            };
          }
        ];
      })
      .config;

    refused = machine [
      collector
      sources
      {
        system.services.wrong = {
          process.argv = ["/bin/wrong"];
          idr.telemetry = {
            labels.job = "mine";
            metrics.neither.format = "prometheus";
            metrics.pushed.tcp.port = 9000;
            metrics.fast = {
              format = "prometheus";
              tcp = {
                port = 9001;
                interval = "0s";
              };
            };
            metrics.secure = {
              format = "prometheus";
              tcp = {
                port = 9123;
                tls.serverName = "example.test";
              };
            };
            profiles.insecure.tcp.port = 9123;
            metrics.lost = {
              format = "prometheus";
              tcp = {
                port = 9002;
                unit = "missing";
              };
            };
            logs.fileless.format = "text";
            logs.filed.file = "/var/log/wrong/wrong.log";
            dashboards = {
              empty.file = shopDashboard;
              named = {
                file = shopDashboard;
                inputs."bad-name".signal = "metrics";
              };
              astray = {
                file = shopDashboard;
                inputs.metrics = {
                  signal = "metrics";
                  source = "nowhere";
                };
              };
            };
            profiles.bare = {};
            profiles.pulled = {
              format = "pyroscope";
              tcp.port = 9003;
            };
            traces."a/b" = {};
            otlp = {
              grpcPort = 4000;
              httpPort = 4000;
            };
            pyroscope.port = 4000;
            beyla.enable = true;
            alerts = {
              "9lives".rules.Up.expr = "up == 1";
              naming.rules."bad-name".expr = "up == 1";
              naming.rules.Labeled = {
                expr = "up == 1";
                labels.alert-team = "ops";
                annotations.summary = "Up.";
              };
              logs = {
                language = "logql";
                rules.Errors.expr = ''count_over_time({source="wrong"}[5m]) > 0'';
                tests = [{interval = "1m";}];
              };
            };
          };
        };
        system.services.host.process.argv = ["/bin/host"];
        boot.kernel.sysctl."net.ipv4.ip_unprivileged_port_start" = 0;
        systemd.services = {
          twice.serviceConfig.ExecStart = "/bin/twice";
          helper.serviceConfig = {
            ExecStart = "/bin/helper";
            NetworkNamespacePath = workload "shop";
          };
          split-a.serviceConfig = {
            ExecStart = "/bin/split-a";
            NetworkNamespacePath = physical;
          };
          split-b.serviceConfig.ExecStart = "/bin/split-b";
          rogue.serviceConfig = {
            ExecStart = "/bin/rogue";
            NetworkNamespacePath = physical;
          };
        };
        idr.telemetry = {
          labels.Environment = "test";
          sources = {
            plain.units = ["plain-other.service"];
            kernel.units = ["kernel-thing.service"];
            audit.beyla = {
              enable = true;
              instrument = [{exe_path = "*/bin/auditd";}];
            };
            thief.units = ["shop.service"];
            twice = {
              units = ["twice.service"];
              logs.copy = {
                format = "text";
                file = "/var/log/shop/access.log";
              };
              metrics.v4 = {
                format = "prometheus";
                tcp = {
                  port = 9500;
                  unit = "twice.service";
                };
              };
              metrics.v6 = {
                format = "prometheus";
                tcp = {
                  port = 9500;
                  address = "::1";
                  unit = "twice.service";
                };
              };
            };
            helper = {
              units = ["helper.service"];
              traces.spans = {};
            };
            split = {
              units = ["split-a.service" "split-b.service"];
              logs.events = {};
            };
            rogue = {
              units = ["rogue.service"];
              metrics.app = {
                format = "prometheus";
                tcp = {
                  port = 9600;
                  unit = "rogue.service";
                };
              };
            };
          };
          unitNamespaces = {
            "ghost.service" = "/run/netns/ghost";
            "helper.service" = workload "shop";
            "split-a.service" = physical;
          };
          helperUnits.nobody = ["nobody.service"];
        };
      }
    ];
    twoCollectors = machine [
      collector
      {
        system.services.second = {
          process.argv = ["/bin/second"];
          idr.telemetry.collector.enable = true;
        };
      }
    ];
    # A collector in a namespace that it shares, and does not declare.
    astray = machine [
      {
        system.services.astray = {
          process.argv = ["/bin/astray"];
          idr.telemetry.collector.enable = true;
          systemd.service.serviceConfig.NetworkNamespacePath = physical;
        };
      }
    ];
    # The checks of the machine's alert groups, by language.
    verification = config: language: lib.findFirst (check: check.name == "idr-telemetry-alerts-${language}") null config.system.checks;
    verifications = config: lib.filter (check: lib.hasPrefix "idr-telemetry-alerts-" check.name) config.system.checks;
    # The same groups on a machine of another name and labels.
    alike = machine [
      collector
      sources
      {
        networking.hostName = lib.mkForce "telemetry-alike";
        idr.telemetry.labels.environment = lib.mkForce "alike";
      }
    ];
    # Groups that their tools refuse while the machine is built.
    alerting = alerts:
      machine [
        collector
        {
          system.services.alerting = {
            process.argv = ["/bin/alerting"];
            idr.telemetry = {inherit alerts;};
          };
        }
      ];
    broken = alerting {
      syntax.rules.Broken.expr = "up{";
      logs = {
        language = "logql";
        rules.Unparsable.expr = "up == 0";
      };
    };
    untested = alerting {
      availability = {
        rules.Down = {
          expr = "up == 0";
          for = "5m";
        };
        tests = [
          {
            interval = "1m";
            input_series = [
              {
                series = "up";
                values = "1x15";
              }
            ];
            alert_rule_test = [
              {
                eval_time = "10m";
                alertname = "Down";
                exp_alerts = [{exp_labels = {};}];
              }
            ];
          }
        ];
      };
    };
    # A dashboard that refers to a variable that it does not declare.
    strayDashboard = machine [
      collector
      {
        system.services.stray = {
          process.argv = ["/bin/stray"];
          idr.telemetry = {
            metrics.app = {
              format = "prometheus";
              tcp.port = 9100;
            };
            dashboards.stray = {
              file = shopDashboard;
              inputs.metrics.signal = "metrics";
            };
          };
        };
      }
    ];
    refusedBuild = config: language: pkgs.testers.testBuildFailure (verification config language);

    declaring = declarations:
      (machine [
        {
          system.services.x = {
            process.argv = ["/bin/x"];
            idr.telemetry = declarations;
          };
        }
      ])
      .system
      .services
      .x
      .idr
      .telemetry;
  in {
    checks.telemetry-evaluation = assert inventory.machine
    == {
      name = "telemetry-test";
      labels.environment = "test";
    };
    assert inventory.collector == "telemetry-collector";
    assert lib.attrNames inventory.sources == ["audit" "exporter" "host" "idr-mesh" "idr-networkd" "idr-secrets" "idr-underlay" "kernel" "network" "plain" "shop" "telemetry-collector" "unattributed"];
    # A mesh workload: its legs cross into its own namespace.
    assert inventory.sources.shop
    == {
      labels = {
        environment = "test";
        team = "shop";
      };
      journal.stages = [];
      units = lib.sort lib.lessThan (lib.unique (["shop-admin.service" "shop.service" "${follower "shop" "access" "/var/log/shop/access.log"}.service"] ++ collecting.idr.telemetry.helperUnits.shop));
      templates = [];
      otlp = {
        grpc = "${push "shop"}:4317";
        http = "${push "shop"}:4318";
        signals = ["traces"];
      };
      pyroscope.address = "${push "shop"}:4040";
      metrics.app = {
        address = "${pull "shop"}:9100";
        path = "/metrics";
        interval = 60;
      };
      files = "/run/idr-telemetry/files/shop";
      profiles.cpu.address = "${pull "shop"}:9300";
      beyla.instrument = [{exe_path = "*/bin/shop";}];
      # Enabled dashboards, each input with its source.
      dashboards.beyla = {
        file = collecting.system.services.shop.idr.telemetry.dashboards.beyla.file;
        folder = "Beyla";
        sourceVariable = "source";
        inputs.metrics = {
          signal = "metrics";
          source = "shop";
          optional = false;
          label = null;
        };
      };
      dashboards.overview = {
        file = shopDashboard;
        folder = "Shop";
        sourceVariable = null;
        inputs = {
          metrics = {
            signal = "metrics";
            source = "shop";
            optional = false;
            label = null;
          };
          node = {
            signal = "metrics";
            source = "exporter";
            optional = true;
            label = null;
          };
        };
      };
      # Enabled groups with their enabled rules, as the rulers read them.
      alerts.availability = {
        language = "promql";
        group = {
          name = "availability";
          interval = "30s";
          rules = [
            {
              alert = "ShopDown";
              expr = ''up{source="shop"} == 0'';
              for = "300s";
              labels.severity = "page";
              annotations.summary = "The shop on {{ $labels.machine }} is down.";
            }
          ];
        };
      };
    };
    # A modular service outside the mesh, in the root namespace.
    assert inventory.sources.plain
    == {
      labels.environment = "test";
      journal.stages = [];
      units = ["plain.service"];
      templates = [];
      otlp = {
        grpc = "${push "plain"}:4317";
        http = "${push "plain"}:4318";
        signals = ["logs"];
      };
      pyroscope.address = "${push "plain"}:4040";
      metrics.app = {
        address = "${pull "plain"}:9101";
        path = "/stats";
        interval = 15;
      };
      files = null;
      profiles = {};
      beyla = null;
      dashboards = {};
      alerts.errors = {
        language = "logql";
        group = {
          name = "errors";
          rules = [
            {
              alert = "PlainErrors";
              expr = ''sum by (machine) (count_over_time({source="plain"} |= "error" [5m])) > 0'';
              keep_firing_for = "600s";
            }
          ];
        };
      };
    };
    # A host source in physical, whose own labels win.
    assert inventory.sources.exporter
    == {
      labels.environment = "staging";
      journal.stages = [];
      units = ["exporter.service" "${follower "exporter" "debug" "/var/lib/exporter/debug.log"}.service"];
      templates = ["exporter-worker@.service"];
      otlp = {
        grpc = "${push "exporter"}:4317";
        http = "${push "exporter"}:4318";
        signals = ["logs"];
      };
      pyroscope.address = "${push "exporter"}:4040";
      metrics.node = {
        address = "${pull "exporter"}:9105";
        path = "/metrics";
        interval = 60;
      };
      files = null;
      profiles = {};
      beyla = null;
      dashboards = {};
      alerts.exporter = {
        language = "promql";
        group = {
          name = "exporter";
          rules = [
            {
              alert = "ExporterDown";
              expr = ''up{source="exporter"} == 0'';
            }
          ];
        };
      };
    };
    assert inventory.sources.host
    == {
      labels = {
        environment = "test";
        tier = "base";
      };
      journal.stages = [];
      units = [];
      templates = [];
      otlp = null;
      pyroscope = null;
      metrics = {};
      files = null;
      profiles = {};
      beyla = null;
      dashboards = {};
      alerts.load = {
        language = "promql";
        group = {
          name = "load";
          rules = [
            {
              alert = "HostLoad";
              expr = "node_load1 > 64";
              for = "3600s";
            }
          ];
        };
      };
    };
    assert inventory.sources.unattributed.labels == {environment = "test";} && inventory.sources.unattributed.alerts == {};
    # Each language's groups are checked while the machine is built, by a
    # derivation that machines with the same groups share.
    assert map (check: check.name) (verifications collecting) == ["idr-telemetry-alerts-logql" "idr-telemetry-alerts-promql"];
    assert (verification alike "promql").drvPath == (verification collecting "promql").drvPath;
    assert verifications idle == [];
    # The collector's source holds the legs and the copier.
    assert lib.sort lib.lessThan inventory.sources.telemetry-collector.units
    == lib.sort lib.lessThan (["telemetry-collector.service" "idr-telemetry-files.service" "idr-telemetry-scrape.service"] ++ collecting.idr.telemetry.helperUnits.telemetry-collector or [] ++ map (leg: "${leg}.socket") legs ++ map (leg: "${leg}.service") legs);
    # The preset's source network adds the legs of physical and root.
    assert lib.length legs == 17;
    assert collecting.systemd.services.idr-networkd.environment.IDR_NETWORK_OTLP_HTTP == "http://${shared "idr-networkd"}:1018/v1/traces";
    assert lib.allUnique [(pull "shop") (push "shop") (pull "plain") (push "plain") (shared "plain") (pull "exporter") (push "exporter") (shared "exporter")];
    assert lib.all (address: builtins.match "127\\.([1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-4])\\.[0-9]+\\.[0-9]+" address != null) [(pull "shop") (push "plain") (shared "exporter")];
    # Where each program sends OTLP, and what the machine hands down.
    assert (telemetry "shop").otlp.grpc == "localhost:4317" && (telemetry "shop").otlp.http == "localhost:4318";
    assert (telemetry "plain").otlp.grpc == "${shared "plain"}:1017" && (telemetry "plain").otlp.http == "${shared "plain"}:1018";
    assert collecting.idr.telemetry.sources.exporter.otlp.grpc == "${shared "exporter"}:1017";
    assert (telemetry "shop").pyroscope.address == "localhost:4040";
    assert (telemetry "plain").pyroscope.address == "${shared "plain"}:1019";
    assert collecting.idr.telemetry.sources.exporter.pyroscope.address == "${shared "exporter"}:1019";
    assert (telemetry "telemetry-collector").otlp.grpc == null && (telemetry "telemetry-collector").pyroscope.address == null;
    assert (telemetry "shop").collecting && collecting.idr.telemetry.collecting;
    assert (telemetry "shop").collector.inventory == null;
    # Only the scrape gateway can reach the private socket to each workload.
    assert let
      unit = socket "pull" "shop" 9100;
    in
      lib.hasPrefix "/run/idr-telemetry-pulls/" (lib.head unit.listenStreams)
      && unit.socketConfig.SocketGroup == "idr-telemetry-pulls"
      && unit.socketConfig.SocketMode == "0660"
      && unit.unitConfig.DefaultDependencies == false
      && unit.unitConfig.ConditionPathExists == [(workload "telemetry-collector") (workload "shop")]
      && lib.sort lib.lessThan unit.wantedBy == ["idr-mesh-netns@shop.service" "idr-mesh-netns@telemetry-collector.service" "multi-user.target" "sysinit-reactivation.target"]
      && lib.sort lib.lessThan unit.partOf == [(netns "shop") (netns "telemetry-collector")]
      && unit.conflicts == ["shutdown.target"]
      && unit.requires == []
      && unit.wants == []
      && unit.bindsTo == [];
    assert let
      unit = proxy "pull" "shop" 9100;
    in
      unit.serviceConfig.NetworkNamespacePath
      == workload "shop"
      && unit.serviceConfig.ExecStart == proxyd "--exit-idle-time=90s 127.0.0.1:9100"
      && unit.serviceConfig.IPAddressAllow == "127.0.0.1"
      && unit.serviceConfig.DynamicUser
      && unit.requires == ["${legNamed "pull" "shop" 9100}.socket"];
    assert (proxy "pull" "shop" 9300).serviceConfig.ExecStart == proxyd "--exit-idle-time=90s ::1:9300";
    # Pushed from a workload: the socket on its loopback, before its units.
    assert let
      unit = socket "push" "shop" 4317;
    in
      unit.listenStreams
      == ["127.0.0.1:4317" "[::1]:4317"]
      && unit.socketConfig.NetworkNamespacePath == workload "shop"
      && unit.unitConfig.DefaultDependencies == false
      && lib.sort lib.lessThan unit.before == ["shop-admin.service" "shop.service" "shutdown.target" "sysinit-reactivation.target"];
    assert let
      unit = proxy "push" "shop" 4318;
    in
      unit.serviceConfig.NetworkNamespacePath
      == workload "telemetry-collector"
      && unit.serviceConfig.ExecStart == proxyd "${push "shop"}:4318";
    # Profiles pushed with an SDK: the same, on a port of their own.
    assert let
      unit = socket "push" "shop" 4040;
    in
      unit.listenStreams
      == ["127.0.0.1:4040" "[::1]:4040"]
      && unit.socketConfig.NetworkNamespacePath == workload "shop"
      && unit.description == "Telemetry of shop: profiles to the collector"
      && (proxy "push" "shop" 4040).serviceConfig.ExecStart == proxyd "${push "shop"}:4040"
      && (proxy "push" "shop" 4040).serviceConfig.NetworkNamespacePath == workload "telemetry-collector";
    assert (socket "push" "shop" 4317).description == "Telemetry of shop: OTLP to the collector";
    # Outside the mesh: the socket or the proxy in the root namespace.
    assert !((socket "push" "plain" 1017).socketConfig ? NetworkNamespacePath) && (socket "push" "plain" 1017).listenStreams == ["${shared "plain"}:1017"];
    assert (socket "push" "plain" 1017).unitConfig.ConditionPathExists == [(workload "telemetry-collector")];
    assert (proxy "push" "plain" 1018).serviceConfig.ExecStart == proxyd "${push "plain"}:4318";
    assert (socket "push" "plain" 1019).listenStreams == ["${shared "plain"}:1019"] && (proxy "push" "plain" 1019).serviceConfig.ExecStart == proxyd "${push "plain"}:4040";
    assert !((proxy "pull" "plain" 9101).serviceConfig ? NetworkNamespacePath);
    assert let
      gateway = collecting.systemd.services.idr-telemetry-scrape.serviceConfig;
    in
      gateway.NetworkNamespacePath == workload "telemetry-collector" && lib.hasInfix "/bin/envoy " gateway.ExecStart && gateway.SupplementaryGroups == ["idr-telemetry-pulls"];
    # In physical, a namespace that many sources share.
    assert (proxy "pull" "exporter" 9105).serviceConfig.NetworkNamespacePath == physical;
    assert lib.elem "idr-physical-netns.service" (socket "pull" "exporter" 9105).partOf;
    assert (socket "push" "exporter" 1017).socketConfig.NetworkNamespacePath == physical;
    assert (socket "push" "exporter" 1017).before == ["shutdown.target" "sysinit-reactivation.target" "exporter.service"];
    assert (socket "push" "exporter" 1019).socketConfig.NetworkNamespacePath == physical && (socket "push" "exporter" 1019).listenStreams == ["${shared "exporter"}:1019"];
    # The copier and its group exist while the machine collects.
    assert collecting.systemd.services.idr-telemetry-files.serviceConfig.Group == "idr-telemetry";
    assert collecting.users.groups ? idr-telemetry;
    # A log file: a unit of the machine follows it as root that can only
    # read, around the source's services; the source claims the unit, and
    # nothing is pushed for it.
    assert lib.sort lib.lessThan followers == [(follower "exporter" "debug" "/var/lib/exporter/debug.log") (follower "shop" "access" "/var/log/shop/access.log")];
    assert let
      name = follower "shop" "access" "/var/log/shop/access.log";
      unit = collecting.systemd.services.${name};
    in
      lib.hasSuffix ''" "/var/log/shop/access.log" "/var/lib/idr-telemetry-logs/${name}/position.json"'' unit.serviceConfig.ExecStart
      && unit.serviceConfig.CapabilityBoundingSet == ["CAP_DAC_READ_SEARCH"]
      && !(unit.serviceConfig ? User || unit.serviceConfig ? DynamicUser)
      && unit.serviceConfig.SyslogIdentifier == "access"
      && unit.serviceConfig.StateDirectory == "idr-telemetry-logs/${name}"
      && unit.serviceConfig.SyslogLevelPrefix
      && unit.unitConfig.DefaultDependencies == false
      && lib.sort lib.lessThan unit.before == ["shop-admin.service" "shop.service" "shutdown.target"]
      && unit.wantedBy == ["multi-user.target"];
    assert collecting.systemd.services.${follower "exporter" "debug" "/var/lib/exporter/debug.log"}.before == ["shutdown.target" "exporter.service"];
    assert inventory.sources.shop.otlp.signals == ["traces"];
    assert failed collecting == [];
    # Without a collector, nothing exists, and programs still learn where to
    # send.
    assert machineUnits idle == [] && !(idle.users.groups ? idr-telemetry) && !idle.idr.telemetry.collecting;
    assert idle.system.services.shop.idr.telemetry.otlp.grpc == "localhost:4317";
    assert idle.system.services.plain.idr.telemetry.otlp.grpc == "${shared "plain"}:1017";
    assert idle.system.services.shop.idr.telemetry.pyroscope.address == "localhost:4040";
    assert failed idle == [];
    assert !container.idr.telemetry.collecting && container.system.services.telemetry-collector.idr.telemetry.collector.inventory == null;
    # The service module evaluates on its own.
    assert alone.system.services.app.idr.telemetry.otlp.grpc == null && alone.system.services.app.idr.telemetry.pyroscope.address == null && !alone.system.services.app.idr.telemetry.collecting;
    # Mistakes.
    assert refuses twoCollectors "one collector at most, but second and telemetry-collector";
    assert refuses astray "astray.service runs in /run/netns/physical, but is listed in the root namespace";
    assert refuses astray "the collector astray must run in a network namespace of its own";
    assert refuses refused "idr.telemetry.labels: names match [a-z][a-z0-9_]* and are none of machine, source, job, instance, endpoint, service_name, unit, level, pid, syslog_identifier: job";
    assert refuses refused "idr.telemetry.metrics of format prometheus need exactly one of tcp and file: neither";
    assert refuses refused "idr.telemetry.metrics of format otlp are pushed by the program and take neither tcp nor file: pushed";
    assert refuses refused "idr.telemetry.profiles of format pprof need tcp: bare.";
    assert refuses refused "idr.telemetry.profiles of format pyroscope are pushed by the program and take no tcp: pulled.";
    assert refuses refused "idr.telemetry.pyroscope.port must differ from otlp.grpcPort and otlp.httpPort.";
    assert refuses refused "idr.telemetry.beyla.instrument must select the processes that Beyla instruments while beyla.enable is true.";
    assert refuses refused "tcp.interval must be at least 1s: fast";
    assert refuses refused "idr.telemetry: tcp.unit of lost names no unit";
    assert refuses refused "idr.telemetry: declarations are named";
    assert refuses refused "idr.telemetry.otlp.grpcPort and httpPort must differ";
    assert refuses refused "no modular service may be named so: host";
    assert refuses refused "idr.telemetry.labels: names match [a-z][a-z0-9_]* and are none of machine, source, job, instance, endpoint, service_name, unit, level, pid, syslog_identifier: Environment";
    assert refuses refused "must not take the name of a modular service: plain";
    assert refuses refused "use the same tcp.tls settings";
    assert refuses refused "the implicit sources take only labels, journal.stages, alerts and dashboards: audit, kernel.";
    assert refuses refused "idr.telemetry.alerts: groups are named with letters, digits, _ and -, beginning with a letter: 9lives.";
    assert refuses refused "idr.telemetry.alerts: rules are named with letters, digits and _, beginning with a letter or _: naming.bad-name.";
    assert refuses refused "idr.telemetry.alerts: labels and annotations are named with letters, digits and _, beginning with a letter or _: naming.Labeled.labels.alert-team.";
    assert refuses refused "idr.telemetry.alerts: only groups in promql have tests: logs.";
    assert refuses refused "shop.service is claimed by shop and thief";
    assert refuses refused "idr.telemetry.dashboards: a dashboard reaches Grafana through its inputs, and these have none: empty.";
    assert refuses refused "idr.telemetry.dashboards: inputs and sourceVariable name variables of letters, digits and _, beginning with a letter or _, and distinct from each other: named.bad-name.";
    assert refuses refused "the inputs of dashboards name sources that the machine does not have: wrong.dashboards.astray.inputs.metrics.";
    assert lib.any (check: check.name == "idr-telemetry-dashboards") collecting.system.checks;
    assert refuses refused "have no entry in idr.telemetry.namespaces: /run/netns/ghost";
    assert refuses refused "rogue.service runs in /run/netns/physical, but is listed in the root namespace";
    assert refuses refused "must share one network namespace: split";
    assert refuses refused "bind the ports 1017, 1018 and 1019 that the sources in the root namespace push to: idr-networkd, split, wrong.";
    assert refuses refused "need distinct ports: twice";
    assert refuses refused "a private namespace holds the push endpoints of one source at most: /run/idr-mesh-netns/shop/namespace holds those of helper and shop";
    assert refuses refused "no modular service or host source is named nobody";
    assert refuses refused "idr.telemetry.logs: a file takes format text, and format text a file: filed, fileless.";
    assert refuses refused "a log file is declared once: /var/log/shop/access.log by logs.access of shop and logs.copy of twice.";
    assert lib.all (file:
      throws
      (declaring {
        logs.x = {
          format = "text";
          inherit file;
        };
      }).logs) ["/var/log/x/nested/x.log" "/var/log/../x.log" "/var/log/./x.log" "/var/log/x/.." "/etc/x/x.log" "var/log/x/x.log"];
    assert !(throws
      (declaring {
        logs.x = {
          format = "text";
          file = "/run/x/..x.log";
        };
      }).logs);
    assert throws (declaring {metrics.status.file = "/run/shop/nested/status.prom";}).metrics;
    assert throws (declaring {metrics.status.file = "/run/shop/status.txt";}).metrics;
    assert !(throws (declaring {metrics.status.file = "/var/lib/shop/status.prom";}).metrics);
    assert throws
    (declaring {
      metrics.app.tcp = {
        port = 9000;
        address = "localhost";
      };
    }).metrics;
    assert !(throws
      (declaring {
        metrics.app.tcp = {
          port = 9000;
          address = "fd00::1";
        };
      }).metrics);
      pkgs.runCommand "telemetry-evaluation" {
        # The machine's groups pass their tools and their tests.
        verified = verifications collecting;
        serviceAlerts = import ./service-alerts.nix {inherit top lib machine verification;};
        # Its dashboards refer to their inputs.
        dashboards = lib.findFirst (check: check.name == "idr-telemetry-dashboards") null collecting.system.checks;
      } ''
        grep --quiet "could not parse expression" ${refusedBuild broken "promql"}/testBuildFailure.log
        grep --quiet "could not parse expression" ${refusedBuild broken "logql"}/testBuildFailure.log
        grep --quiet "alertname: Down" ${refusedBuild untested "promql"}/testBuildFailure.log
        grep --quiet "refers to the variable node, which is neither an input" ${pkgs.testers.testBuildFailure (lib.findFirst (check: check.name == "idr-telemetry-dashboards") null strayDashboard.system.checks)}/testBuildFailure.log
        touch $out
      '';
  };
}
