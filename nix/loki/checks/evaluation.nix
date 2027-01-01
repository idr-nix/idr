# How idr.loki and the sink modules of two machines' collectors become Loki's
# settings and unit, and which mistakes evaluation refuses. Building the check
# also builds Loki's verification of the settings, and runs the unit's start
# step that writes them, with a synthetic secret. The rules of two
# definitions, the directory that the ruler reads, the Alertmanager that
# alerting rules need and the remote write that recording rules need. The
# alerts on Loki's own metrics, which promtool tests.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.stdenv.hostPlatform) system;
    lokiId = "10c100000001";
    nixos = hostName: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              # What the assertions of NixOS itself require.
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              system.stateVersion = "26.11";
              networking.hostName = hostName;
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
    # Loki's machine, with modules of Loki's service and of the machine.
    machineWith = extra: modules:
      nixos "logs" ([
          {
            system.services.logs = {
              imports = [top.self.modules.service.loki] ++ modules;
              idr.mesh.id = lokiId;
            };
          }
        ]
        ++ extra);
    machine = machineWith [];
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);
    throws = value: !(builtins.tryEval (builtins.deepSeq value null)).success;
    service = config: config.system.services.logs;
    settings = config: (service config).idr.loki.settings;
    unit = config: config.systemd.services.logs;
    # The start step that writes the settings: the program, the template and
    # the file.
    startStep = config: let
      found = lib.filter (lib.hasInfix "idr-render-settings") (unit config).serviceConfig.ExecStartPre;
    in
      assert lib.length found == 1; lib.splitString " " (lib.head found);
    verified = config: let
      found = lib.filter (trigger: lib.isDerivation trigger && lib.hasSuffix "-verified" trigger.name) (unit config).restartTriggers;
    in
      assert lib.length found == 1; lib.head found;

    schema = {
      from = "2026-12-01";
      store = "tsdb";
      object_store = "filesystem";
      schema = "v13";
      index = {
        prefix = "index_";
        period = "24h";
      };
    };
    # A machine's collector, which sends the logs of every source to Loki,
    # and a workload that pushes logs with OTLP under the given labels.
    collectorId = "a110c0000001";
    collector = buffer: labels: {
      imports = [top.self.modules.nixos.alloy];
      system.services.alloy = {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = collectorId;
        idr.alloy = {
          sinks.logs = {
            kind = "loki";
            id = lokiId;
            psk.exec = "printf synthetic-psk";
            inherit buffer;
          };
          routes = [{to = ["logs"];}];
        };
      };
      system.services.shop = {
        imports = [top.self.modules.service.mesh];
        idr.mesh.id = "555555555555";
        process.argv = ["/bin/shop"];
        idr.telemetry = {
          inherit labels;
          logs.app = {};
        };
      };
    };
    edge = nixos "edge" [(collector "6h" {team = "shop";})];
    # A collector that sends through Loki's gateway, to two tenants on ports
    # of their own, and Loki with that gateway.
    gatewayId = "10c100000011";
    gatedEdge = auditPort:
      nixos "edge" [
        (collector "6h" {})
        {
          system.services.alloy.idr.alloy = {
            sinks.logs.id = lib.mkForce gatewayId;
            sinks.audit = {
              kind = "loki";
              id = gatewayId;
              psk.exec = "printf synthetic-psk";
              tenant = "audit";
              port = auditPort;
            };
            routes = [{to = ["audit"];}];
          };
        }
      ];
    gatedWith = edgeConfig: modules:
      machine ([
          {
            idr.loki.settings.schema_config.configs = [schema];
            idr.loki.gateway.id = gatewayId;
            imports = lib.concatMap (sink:
              top.idr-lib.alloy.sinkModules {
                service = "alloy";
                inherit sink;
              } {edge.config = edgeConfig;}) ["logs" "audit"];
          }
        ]
        ++ modules);
    gated = gatedWith (gatedEdge 3102) [];
    gateway = config: (service config).services.gateway;
    routeTable = port: lib.findFirst (table: table.name == "tenant-${toString port}") null (gateway gated).idr.envoy.resources.routes;
    # Secret bytes that must never reach the store as Loki's settings.
    marker = "synthetic-s3-key-never-in-the-store";
    # An index label of the operator's own.
    namespaced = {
      action = "index_label";
      attributes = ["k8s.namespace.name"];
    };

    plain = machine [{idr.loki.settings.schema_config.configs = [schema];}];
    # Loki's machine runs a collector too, whose sources include Loki, and
    # Loki imports the sink modules of both machines.
    fleet =
      machineWith [
        (collector "8d" {
          tier = "base";
          team = "crm";
        })
        ({config, ...}: {
          system.services.logs.imports =
            top.idr-lib.alloy.sinkModules {
              service = "alloy";
              sink = "logs";
            } {
              edge.config = edge;
              logs.config = config;
            };
        })
      ] [
        {
          idr.loki.settings = {
            schema_config.configs = [schema];
            limits_config.otlp_config.resource_attributes.attributes_config = [namespaced];
          };
        }
      ];
    manual = machine [
      {
        idr.loki.settings = {
          schema_config.configs = [schema];
          memberlist.join_members = ["dns+10c100000001.mesh:7946"];
        };
      }
    ];
    replicaMode.idr.loki.replicas = {
      enable = true;
      psk.exec = "printf synthetic-replica-psk";
    };
    s3Period = schema // {object_store = "s3";};
    replicaStore = {config, ...}: let
      s3 = {
        endpoint = "s3.example.test";
        region = "us-east-1";
        s3forcepathstyle = true;
        access_key_id = "loki";
        secret_access_key = config.idr.secrets.s3;
      };
    in {
      idr.secrets.s3.exec = "printf %s ${marker}";
      idr.loki.settings = {
        schema_config.configs = [s3Period];
        storage_config.aws = s3 // {bucketnames = "logs";};
        ruler.storage = {
          type = "s3";
          s3 = s3 // {bucketnames = "rules";};
        };
      };
    };
    replicas = machine [replicaMode replicaStore];
    replicaPorts = machine [
      replicaMode
      replicaStore
      {
        idr.loki.settings = {
          memberlist = {
            bind_port = 7947;
            advertise_port = 7947;
          };
          server.grpc_listen_port = 9195;
        };
      }
    ];
    localReplica = machine [replicaMode {idr.loki.settings.schema_config.configs = [schema];}];
    namedLocalReplica = machine [
      replicaMode
      {
        idr.loki.settings = {
          schema_config.configs = [(schema // {object_store = "local-disk";})];
          storage_config.named_stores.filesystem.local-disk.directory = "/var/lib/loki-logs/chunks";
        };
      }
    ];
    writableLocalReplica = machine [
      replicaMode
      replicaStore
      {
        idr.loki.settings = {
          storage_config.use_thanos_objstore = true;
          ruler_storage.filesystem.dir = "/var/lib/loki-logs/rules";
        };
      }
    ];
    badGossipReplica = machine [
      replicaMode
      replicaStore
      {
        idr.loki.settings.memberlist = {
          abort_if_fast_join_fails = true;
          bind_addr = ["0.0.0.0"];
          rejoin_interval = "0m";
        };
      }
    ];
    singleSettingsReplica = machine [
      replicaMode
      replicaStore
      {
        idr.loki.settings = {
          target = "write";
          ingester.lifecycler.ring.kvstore.store = "inmemory";
          server.grpc_listen_address = "127.0.0.1";
        };
      }
    ];
    # An object store with a secret key, from a later date, listed first.
    secretive = machine [
      ({config, ...}: {
        idr.secrets.s3.exec = "printf %s ${marker}";
        idr.loki.settings = {
          schema_config.configs = [
            (schema
              // {
                from = "2026-12-05";
                object_store = "s3";
              })
            schema
          ];
          storage_config.aws = {
            endpoint = "s3.example.test";
            region = "local";
            bucketnames = "logs";
            access_key_id = "loki";
            secret_access_key = config.idr.secrets.s3;
          };
        };
      })
    ];
    alertmanagerId = "a1e100000001";
    # A source's group, as the sink modules of two machines deliver it.
    errors = {
      interval = "1m";
      rules = [
        {
          alert = "ShopErrors";
          expr = ''sum by (machine) (count_over_time({source="shop"} |= "error" [5m])) > 10'';
          for = "5m";
        }
      ];
    };
    delivered = machineName: group: {
      _file = "idr.alloy.sinks.logs of ${machineName}";
      idr.loki.rules.anonymous.shop.errors = group;
    };
    recording = {
      idr.loki.rules.anonymous.operations.volume.rules = [
        {
          record = "source:log_lines:rate5m";
          expr = "sum by (source) (rate({job=\"journal\"}[5m]))";
        }
      ];
    };
    writing.idr.loki.settings.ruler.remote_write = {
      enabled = true;
      clients.metrics.url = "http://cccccccccccc.mesh:8080/api/v1/push";
    };
    withSchema = {idr.loki.settings.schema_config.configs = [schema];};
    notifying = {
      idr.loki.alertmanager = {
        id = alertmanagerId;
        psk.exec = "printf synthetic-psk";
      };
    };
    # The Alertmanager's service, which imports the module of
    # idr.loki.alertmanager, with a stand-in for its own module's port.
    alertmanager = port: {config, ...}: {
      system.services.alerts = {
        imports = [
          config.system.services.logs.idr.loki.alertmanager.module
          {options.idr.alertmanager.port = lib.mkOption {type = lib.types.port;};}
        ];
        idr.mesh.id = alertmanagerId;
        idr.alertmanager.port = port;
        process.argv = ["/bin/alertmanager"];
      };
    };
    alerting = machineWith [(alertmanager 9093)] [withSchema notifying writing (delivered "edge" errors) (delivered "logs" errors) recording];
    silent = machine [withSchema (delivered "edge" errors)];
    recordingOnly = machine [withSchema recording];
    written = machine [withSchema writing];
    recorded = machine [withSchema writing recording];
    # With Thanos' clients, Loki takes the store of its rules from
    # ruler_storage, which the settings leave at Loki's default.
    thanos = machine [withSchema writing recording {idr.loki.settings.storage_config.use_thanos_objstore = true;}];
    named = machine [withSchema (delivered "edge" errors) {idr.loki.settings.ruler.alertmanager_url = "http://alertmanager.example.com:9093";}];
    customAlertmanager = machine [withSchema notifying {idr.loki.settings.ruler.alertmanager_url = "https://alertmanager.example.com";}];
    unpatched = machine [withSchema notifying {idr.loki.package = pkgs.grafana-loki;}];
    misdirected = machineWith [(alertmanager 9094)] [withSchema notifying];
    broken = machine [
      withSchema
      {
        idr.loki.rules.anonymous.shop.broken.rules = [
          {
            alert = "Broken";
            expr = "up == 0";
          }
        ];
      }
    ];
    rulesOf = config: (service config).configData.rules.source;
    refusedRules = pkgs.testers.testBuildFailure (rulesOf broken);

    # A machine with a collector: an instance alone, replicas, and instances
    # whose compaction the alerts do not know.
    clusterId = "10c100000002";
    unknownCompaction = {
      hourly.compactor.compaction_interval = "1h";
      joined.memberlist.join_members = ["loki.example.test:7946"];
      shared.compactor.compactor_ring.kvstore.store = "memberlist";
    };
    monitored = machineWith [
      (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
      {
        system.services =
          lib.mapAttrs (_: settings: {
            imports = [top.self.modules.service.loki withSchema];
            idr.loki = {inherit settings;};
          })
          unknownCompaction;
      }
      {
        system.services.cluster = {
          imports = [top.self.modules.service.loki replicaMode replicaStore ./alert-tests.nix];
          idr.mesh.id = clusterId;
          idr.loki.settings = {
            compactor.compaction_interval = "10m0s";
            ingester.wal.disk_full_threshold = 0.8;
          };
        };
        system.services.hourly.idr.telemetry.alerts.idr-loki.rules = {
          IdrLokiRequestsFailing.for = "30m";
          IdrLokiQueriesSlow.enable = false;
        };
      }
    ] [withSchema ./alert-tests.nix];
    # The groups as the rulers get them, with their enabled rules.
    alertGroups = source:
      lib.filterAttrs (name: _: lib.hasPrefix "idr-loki" name)
      monitored.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.${source}.alerts;
    alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) (alertGroups source).idr-loki.group.rules);
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};

    refused = machine [
      {
        idr.loki.port = 3101;
        idr.loki.settings = {
          server.http_listen_port = 3200;
          internal_server.enable = false;
        };
        idr.loki.collectors.${collectorId}.ports = [3200];
      }
    ];

    # Everything that a plain instance runs with, owned settings included.
    expected = pkgs.writeText "loki-expected.json" (builtins.toJSON {
      analytics.reporting_enabled = false;
      common = {
        instance_addr = "127.0.0.1";
        path_prefix = "/var/lib/loki-logs";
        replication_factor = 1;
        ring.kvstore.store = "inmemory";
      };
      compactor = {
        delete_request_store = "filesystem";
        retention_enabled = true;
      };
      ingester.lifecycler.min_ready_duration = "0s";
      internal_server = {
        enable = true;
        http_listen_address = "127.0.0.1";
        http_listen_port = 3101;
        grpc_listen_address = "127.0.0.1";
        register_instrumentation = true;
      };
      limits_config = {
        deletion_mode = "disabled";
        otlp_config.resource_attributes = {
          ignore_defaults = true;
          attributes_config = [
            {
              action = "index_label";
              attributes = ["machine" "source" "service.name"];
            }
          ];
        };
      };
      ruler = {
        storage = {
          type = "local";
          local.directory = "/etc/system-services/logs/rules";
        };
        poll_interval = "1m";
        wal.dir = "/var/lib/loki-logs/ruler-wal";
      };
      schema_config.configs = [schema];
      server = {
        grpc_listen_address = "127.0.0.1";
        http_listen_port = 3100;
      };
      storage_config.filesystem.directory = "/var/lib/loki-logs/chunks";
    });

    secretCredential = lib.head (lib.splitString ":" (lib.head (unit secretive).serviceConfig.LoadCredential));
    loki = lib.getExe' pkgs.grafana-loki "loki";
    jq = lib.getExe pkgs.jq;
  in {
    checks.loki-evaluation =
      # A single instance, reachable by no peer until a module declares one.
      assert (service plain).idr.mesh.peers == {};
      assert (service plain).idr.mesh.healthChecks.ready.http.host == "127.0.0.1" && (service plain).idr.mesh.healthChecks.ready.http.port == 3101 && (service plain).idr.mesh.healthChecks.ready.http.path == "/ready";
      assert (service plain).idr.telemetry.metrics.loki.tcp
      == {
        port = 3101;
        address = "127.0.0.1";
        unit = null;
        path = "/metrics";
        tls = null;
        interval = "60s";
      };
      assert (service plain).idr.telemetry.profiles.loki.tcp.port == 3101;
      assert (unit plain).serviceConfig.TimeoutStartSec == "infinity" && (unit plain).serviceConfig.UMask == "0077";
      assert (unit plain).serviceConfig.LoadCredential == [] && (service plain).idr.secrets-restarts == [];
      assert lib.last (startStep plain) == "/run/loki-logs/config.json";
      assert (service plain).process.argv == [loki "-config.file=/run/loki-logs/config.json"];
      assert (service plain).idr.stateDirectories.default == "/var/lib/private/loki-logs";
      assert !((settings plain).limits_config ? reject_old_samples_max_age);
      assert failed plain == [];
      # The collectors of two machines: the largest buffer, and every label
      # once, sorted, beside the operator's entry.
      assert let
        entries = (settings fleet).limits_config.otlp_config.resource_attributes.attributes_config;
      in
        lib.length entries
        == 2
        && lib.elem namespaced entries
        && lib.elem {
          action = "index_label";
          attributes = ["machine" "source" "service.name" "team" "tier"];
        }
        entries;
      assert (settings fleet).limits_config.reject_old_samples_max_age == "${toString (8 * 86400 + 1800)}s";
      assert lib.unique (service fleet).idr.mesh.peers.${collectorId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 3100;
        }
      ];
      assert failed fleet == [];
      # Operators can also configure the rings directly.
      assert !((settings manual).common ? instance_addr || (settings manual).common ? replication_factor || (settings manual).server ? grpc_listen_address || (settings manual).ingester.lifecycler ? min_ready_duration);
      assert (settings manual).common.path_prefix == "/var/lib/loki-logs";
      assert failed replicas == [] && failed replicaPorts == [];
      assert (service replicas).idr.mesh.rolling.enable;
      assert (service replicas).idr.mesh.healthChecks == (service plain).idr.mesh.healthChecks;
      assert lib.attrNames (service replicas).idr.mesh.peers == [lokiId];
      assert (service replicas).idr.mesh.peers.${lokiId}.psk == (service replicas).idr.loki.replicas.psk;
      assert lib.elem (service replicas).idr.loki.replicas.psk (service replicas).idr.secrets-used;
      assert (service replicas).idr.mesh.peers.${lokiId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 7946;
        }
        {
          proto = "tcp";
          port = 9095;
        }
      ];
      assert (settings replicaPorts).memberlist.join_members == ["dns+${lokiId}.mesh:7947"];
      assert (settings replicaPorts).memberlist.advertise_port == 7947;
      assert (settings replicaPorts).frontend_worker.frontend_address == "[::1]:9195";
      assert (service replicaPorts).idr.mesh.peers.${lokiId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 7947;
        }
        {
          proto = "tcp";
          port = 9195;
        }
      ];
      assert refuses localReplica "needs object storage for every schema period";
      assert refuses namedLocalReplica "needs object storage for every schema period";
      assert refuses writableLocalReplica "any writable rule store";
      assert refuses badGossipReplica "needs membership with periodic rejoin";
      assert refuses badGossipReplica "needs gossip and gRPC on fixed ports reachable";
      assert refuses singleSettingsReplica "needs target = all";
      assert refuses singleSettingsReplica "needs membership with periodic rejoin, shared rings";
      assert refuses singleSettingsReplica "needs gossip and gRPC on fixed ports reachable by its peers";
      # A secret becomes a credential, read when the unit starts. The store
      # of deletion requests is the one of the latest period.
      assert (settings secretive).compactor.delete_request_store == "s3";
      assert (unit secretive).serviceConfig.LoadCredential == ["${secretCredential}:${(service secretive).idr.secrets.s3.path}"];
      assert (service secretive).idr.secrets-restarts == [(service secretive).idr.secrets.s3.restartTarget];
      assert lib.elem (service secretive).idr.secrets.s3.path (map (secret: secret.path) (service secretive).idr.secrets-used);
      assert failed secretive == [];
      # The gateway: linked to Loki, which no collector reaches directly, it
      # opens each tenant's port to the collectors of its sinks, sets the
      # tenant, takes only the pushes and is ready while Loki is.
      assert failed gated == [];
      assert lib.attrNames (service gated).idr.mesh.peers == [gatewayId] && (service gated).idr.mesh.peers.${gatewayId}.link;
      assert (service gated).idr.mesh.peers.${gatewayId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 3100;
        }
      ];
      assert (service gated).idr.loki.collectors.${collectorId}.ports == [];
      assert (gateway gated).idr.mesh.id == gatewayId && (gateway gated).idr.mesh.peers.${lokiId}.link;
      assert (gateway gated).idr.mesh.peers.${collectorId}.psk.source.exec == "printf synthetic-psk";
      assert lib.sort lib.lessThan (map (entry: entry.port) (gateway gated).idr.mesh.peers.${collectorId}.activeInbound) == [3100 3102];
      assert (gateway gated).idr.mesh.healthChecks.backend.http
      == {
        host = "${lokiId}.mesh";
        port = 3100;
        path = "/ready";
        status = 200;
        tls = false;
      };
      assert map (listener: listener.address.socket_address.port_value) (gateway gated).idr.envoy.resources.listeners == [3100 3102];
      assert (routeTable 3102).request_headers_to_add
      == [
        {
          header = {
            key = "X-Scope-OrgID";
            value = "audit";
          };
          append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
        }
      ];
      assert (lib.head (routeTable 3100).request_headers_to_add).header.value == "anonymous";
      assert let
        routes = (lib.head (routeTable 3100).virtual_hosts).routes;
      in
        map (route: route.match.path) (lib.filter (route: route ? route) routes)
        == ["/loki/api/v1/push" "/otlp/v1/logs"]
        && lib.all (route:
          lib.elem {
            name = "x-scope-orgid";
            string_match.exact = "anonymous";
          }
          route.match.headers) (lib.filter (route: route ? route) routes)
        && map (route: route.direct_response.status) (lib.filter (route: route ? direct_response) routes) == [503 503];
      assert refuses (gatedWith (gatedEdge 3102) [{idr.loki.settings.auth_enabled = false;}]) "idr.loki.settings.auth_enabled must be enabled";
      assert refuses (gatedWith (gatedEdge 3100) []) "each port of the gateway takes one tenant, but the collectors' sinks send to anonymous and audit on port 3100.";
      assert refuses (gatedWith (gatedEdge 3102) [{idr.mesh.peers.${collectorId}.psk.exec = "printf synthetic-psk";}]) "the collectors ${collectorId} send through the gateway, and must not be peers of the backend too.";
      assert refuses (gatedWith (gatedEdge 3102) [{idr.loki.gateway.id = lib.mkForce lokiId;}]) "must be another mesh ID than the backend's own.";
      assert refuses (machine [
        {
          idr.loki.settings.schema_config.configs = [schema];
          idr.loki.gateway.id = gatewayId;
          imports = top.idr-lib.alloy.sinkModules {
            service = "alloy";
            sink = "logs";
          } {edge.config = edge;};
        }
      ]) "which names the backend, but the backend takes the collectors only through its gateway: give the sink the gateway's id, ${gatewayId}.";
      # Mistakes.
      assert refuses refused "idr.loki.settings.schema_config.configs of service logs is empty";
      assert refuses refused "idr.loki.settings of service logs sets server.http_listen_port, internal_server:";
      assert refuses refused "the collectors ${collectorId} send to another port than idr.loki.port, 3101.";
      assert refuses refused "Listeners of service logs share a port, so Loki cannot start: idr.loki.port and the internal server on 3101.";
      # Rules: equal groups of two machines are one, unequal ones are refused;
      # the unit stays as it is, as the ruler reads the rules again by itself.
      assert failed alerting == [];
      assert (service alerting).idr.loki.rules.anonymous.shop == {inherit errors;};
      assert recorded.systemd.units."logs.service".unit == written.systemd.units."logs.service".unit;
      assert throws (service (machine [withSchema (delivered "edge" errors) (delivered "core" (errors // {interval = "2m";}))])).idr.loki.rules;
      # Alerting rules need an Alertmanager, recording rules a remote write.
      assert refuses silent "idr.loki.rules of service logs has alerting rules, in the groups anonymous.shop.errors, but Loki sends alerts to no Alertmanager: set idr.loki.alertmanager, or ruler.alertmanager_url in idr.loki.settings.";
      assert refuses recordingOnly "idr.loki.rules of service logs has recording rules, in the groups anonymous.operations.volume, but Loki writes their results nowhere: enable ruler.remote_write in idr.loki.settings";
      assert failed recorded == [] && failed named == [];
      # The rules are where the settings make the ruler look for them.
      assert refuses thanos ''idr.loki.rules of service logs has rules that Loki would not read. They are in /etc/system-services/logs/rules, which Loki reads only with ruler_storage.backend = "local" and ruler_storage.local.directory = "/etc/system-services/logs/rules" in idr.loki.settings.'';
      # The Alertmanager: Loki reaches it, and its service lets Loki in.
      assert (settings alerting).ruler.alertmanager_url == "dns+http://${alertmanagerId}.mesh:9093";
      assert (service alerting).idr.loki.package != pkgs.grafana-loki;
      assert (service customAlertmanager).idr.loki.package == pkgs.grafana-loki;
      assert refuses unpatched "needs a Loki package with AAAA discovery";
      assert (service alerting).idr.mesh.peers.${alertmanagerId}.psk.source.exec == "printf synthetic-psk";
      assert lib.attrNames alerting.system.services.alerts.idr.mesh.peers == [lokiId];
      assert alerting.system.services.alerts.idr.mesh.peers.${lokiId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 9093;
        }
      ];
      assert refuses misdirected "The idr.loki.alertmanager of Loki's service ${lokiId} sends alerts to port 9093, but idr.alertmanager.port of the service ${alertmanagerId} that imports its module is 9094.";
      # Loki's own alerts, and their label, only where a collector runs. The
      # one on compaction only where its schedule and leader are known.
      assert !lib.any (lib.hasPrefix "idr-loki") (lib.attrNames (service plain).idr.telemetry.alerts) && !((service plain).idr.telemetry.labels ? idr_loki_compactor);
      assert lib.attrNames (alertGroups "logs") == ["idr-loki" "idr-loki-compaction"];
      assert lib.attrNames (alertGroups "cluster") == ["idr-loki" "idr-loki-compaction-${clusterId}" "idr-loki-wal-0_8"];
      assert lib.all (source: lib.attrNames (alertGroups source) == ["idr-loki"] && !(monitored.system.services.${source}.idr.telemetry.labels ? idr_loki_compactor)) (lib.attrNames unknownCompaction);
      assert lib.all (source: promql.tested source monitored.system.services.${source} (alertGroups source)) ["logs" "cluster"];
      # An operator's definitions replace the defaults.
      assert (alertRules "hourly").IdrLokiRequestsFailing.for == "1800s";
      assert lib.attrNames (alertRules "hourly") == lib.remove "IdrLokiQueriesSlow" (lib.attrNames (alertRules "logs"));
        pkgs.runCommand "loki-evaluation" {alerts = promql.verification monitored;} ''
          # Loki verified the settings of each unit, which takes schema
          # periods only in the order of their dates.
          cat ${verified plain} ${verified fleet} ${verified secretive} ${verified replicas} ${verified alerting} > /dev/null
          # Envoy validated the gateway's configuration.
          cat ${(gateway gated).configData.generation.source} > /dev/null

          # The secret is in neither the settings nor the unit in the store.
          for file in ${lib.elemAt (startStep secretive) 1} ${secretive.systemd.units."logs.service".unit} ${verified secretive}; do
            if grep --quiet --recursive --fixed-strings ${marker} "$file"; then
              echo "The secret reached $file."
              exit 1
            fi
          done
          grep --quiet --fixed-strings '"secret_access_key":{"@idr-secret@":"${secretCredential}"}' ${lib.elemAt (startStep secretive) 1}

          # The start step writes it in place, as Loki then reads it.
          mkdir credentials
          printf '%s\n' ${marker} > credentials/${secretCredential}
          CREDENTIALS_DIRECTORY=$PWD/credentials ${lib.head (startStep secretive)} ${lib.elemAt (startStep secretive) 1} secretive.json
          test "$(${jq} --raw-output .storage_config.aws.secret_access_key secretive.json)" = ${marker}
          ${loki} -verify-config -config.file=secretive.json

          # A unit without credentials gets no credentials directory. Its
          # settings are all that a plain instance runs with.
          ${lib.head (startStep plain)} ${lib.elemAt (startStep plain) 1} plain.json
          diff <(${jq} --sort-keys . ${expected}) <(${jq} --sort-keys . plain.json)

          test -x ${lib.head (service replicas).process.argv}
          ${jq} --exit-status '
            .common.instance_interface_names == ["idr-mesh"] and
            .common.ring == {instance_enable_ipv6: true, kvstore: {store: "memberlist"}} and
            .common.replication_factor == 3 and .common.instance_addr == null and
            .server.grpc_listen_address == null and
            .memberlist == {bind_addr: ["::"], join_members: ["dns+${lokiId}.mesh:7946"], max_join_retries: 1, rejoin_interval: "5s"} and
            .frontend_worker == {frontend_address: "[::1]:9095"} and
            .ingester.lifecycler.readiness_check_ring_health == false and
            .ingester.wal.flush_on_shutdown and .ruler.enable_sharding and
            .compactor.delete_request_store == "s3" and
            .compactor.deletion_marker_object_store_prefix == "retention-markers/" and
            .schema_config.configs[0].store == "tsdb" and
            .storage_config.aws.bucketnames == "logs" and
            .ruler.storage.type == "s3" and .ruler.storage.s3.bucketnames == "rules" and
            .ruler.storage.s3.secret_access_key == .storage_config.aws.secret_access_key
          ' ${lib.elemAt (startStep replicas) 1} > /dev/null
          ${jq} --exit-status '.ruler.alertmanager_url == "dns+http://${alertmanagerId}.mesh:9093"' ${lib.elemAt (startStep alerting) 1} > /dev/null

          # The ruler's directory: a file for each tenant and namespace, named
          # as the namespace, with its groups sorted by name; empty without
          # rules. lokitool refuses an expression that is not LogQL.
          test -z "$(ls -A ${rulesOf plain})"
          test "$(cd ${rulesOf alerting} && find . -type f | sort | tr '\n' ' ')" = "./anonymous/operations ./anonymous/shop "
          ${jq} --exit-status '.groups == [{name: "errors", interval: "1m", rules: [{alert: "ShopErrors", expr: "sum by (machine) (count_over_time({source=\"shop\"} |= \"error\" [5m])) > 10", for: "5m"}]}]' ${rulesOf alerting}/anonymous/shop > /dev/null
          grep --quiet 'could not parse expression' ${refusedRules}/testBuildFailure.log
          touch "$out"
        '';
  };
}
