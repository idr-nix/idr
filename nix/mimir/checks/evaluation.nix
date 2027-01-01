top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    # A runtime secret reference whose file's name is the secret's.
    secret = name: {
      path = "/run/test-secrets/${name}";
      group = "root";
      reloadTarget = "test-${name}-reload.target";
      restartTarget = "test-${name}-restart.target";
    };
    machine = hostName: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry alloy;};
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
    service = config: config.system.services.metrics;
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);
    throws = value: !(builtins.tryEval (builtins.deepSeq value null)).success;

    mimirService = {
      system.services.metrics = {
        imports = [top.self.modules.service.mimir];
        idr.mesh.id = "cccccccccccc";
      };
    };
    # A machine's collector, which sends the metrics of every source to Mimir.
    collectors = "a110c0000001";
    collector = buffer: {
      system.services.alloy = {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = collectors;
        idr.alloy = {
          sinks.metrics = {
            kind = "mimir";
            id = "cccccccccccc";
            psk.exec = "printf synthetic-psk";
            inherit buffer;
          };
          routes = [{to = ["metrics"];}];
        };
      };
    };
    edge = machine "edge" [(collector "1h")];
    # Node metrics alone also work with an independently managed ruler.
    hostOnly = rules:
      machine "storage" [
        (collector "1h")
        {
          boot.supportedFilesystems = ["zfs"];
          networking.hostId = "abc12345";
          idr.telemetry.sources.host.alerts.idr-filesystem = {inherit rules;};
          system.services.alloy.idr.alloy.routes = lib.mkForce [
            {
              from = ["host"];
              to = ["metrics"];
            }
            {to = [];}
          ];
        }
      ];
    hostRuler = rules: storage:
      machine "metrics" [
        mimirService
        {
          system.services.metrics = {
            imports = [(hostOnly rules).system.services.alloy.idr.alloy.sinks.metrics.module];
            idr.mimir.settings.ruler_storage = storage;
          };
        }
      ];
    # Mimir's machine runs a collector too, which sends Mimir's own metrics,
    # and Mimir imports the sink modules of both machines.
    withCollectors = edge: modules:
      machine "metrics" ([
          mimirService
          (collector "6h")
          ({config, ...}: {
            system.services.metrics.imports =
              top.idr-lib.alloy.sinkModules {
                service = "alloy";
                sink = "metrics";
              } {
                edge.config = edge;
                metrics.config = config;
              };
          })
        ]
        ++ modules);

    plain = machine "metrics" [mimirService];
    blocksStorage = {
      backend = "s3";
      s3 = {
        endpoint = "s3.example.test";
        bucket_name = "metrics";
        access_key_id = "metrics";
        secret_access_key = secret "s3";
      };
    };
    fleet = withCollectors edge [
      {
        system.services.metrics = {
          imports = [./alert-tests.nix];
          idr.mimir.settings = {
            limits.max_global_series_per_user = 2000000;
            blocks_storage = blocksStorage;
          };
        };
      }
    ];
    buffered = withCollectors (machine "edge" [(collector "24h")]) [
      {
        system.services.metrics.idr.telemetry.alerts.idr-mimir.rules = {
          IdrMimirQueriesSlow.enable = false;
          IdrMimirSamplesRejected.for = "1h";
        };
      }
    ];
    # Mimir's alerts on itself, as its own ruler gets them.
    ownAlerts = config: (service config).idr.mimir.rules.anonymous.metrics.idr-mimir.rules;
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
    refused = withCollectors edge [
      {
        system.services.metrics.idr.mimir = {
          port = 9095;
          settings.server = {
            http_listen_port = 9009;
            http_path_prefix = "/mimir/";
          };
        };
      }
    ];
    alertmanagerId = "a1e100000001";
    # A source's group, as the sink modules of two machines deliver it.
    availability = {
      interval = "30s";
      rules = [
        {
          alert = "ShopDown";
          expr = ''up{source="shop"} == 0'';
          for = "5m";
        }
      ];
    };
    delivered = machineName: group: {
      _file = "idr.alloy.sinks.metrics of ${machineName}";
      system.services.metrics.idr.mimir.rules.anonymous.shop.availability = group;
    };
    # Rules of an operator's own, in a namespace and a tenant of their own.
    operations = {
      system.services.metrics.idr.mimir.rules = {
        anonymous.operations.disks.rules = [
          {
            record = "machine:disk_free:ratio";
            expr = "sum by (machine) (node_filesystem_avail_bytes) / sum by (machine) (node_filesystem_size_bytes)";
          }
        ];
        team-b."ops.latency".slow.rules = [
          {
            alert = "Slow";
            expr = "histogram_quantile(0.99, sum by (le) (rate(request_seconds_bucket[5m]))) > 1";
          }
        ];
      };
    };
    # The Alertmanager's service, which imports the module of
    # idr.mimir.alertmanager, with a stand-in for its own module's port.
    alertmanager = id: port: {config, ...}: {
      system.services."alerts-${id}" = {
        imports = [
          config.system.services.metrics.idr.mimir.alertmanager.module
          {options.idr.alertmanager.port = lib.mkOption {type = lib.types.port;};}
        ];
        idr.mesh.id = id;
        idr.alertmanager.port = port;
        process.argv = ["/bin/alertmanager"];
      };
    };
    ruled = machine "metrics" [mimirService (delivered "edge" availability) (delivered "metrics" availability) operations];
    # Rules in a bucket, which leaves the delivered ones out, unless the
    # operator gives them up.
    bucketed = modules: machine "metrics" ([mimirService (delivered "edge" availability) {system.services.metrics.idr.mimir.settings.ruler_storage.backend = "s3";}] ++ modules);
    alerting = machine "metrics" [
      mimirService
      {
        system.services.metrics.idr.mimir.alertmanager = {
          id = alertmanagerId;
          psk.exec = "printf synthetic-psk";
        };
      }
      (alertmanager alertmanagerId 9093)
    ];
    misdirected = machine "metrics" [
      mimirService
      {
        system.services.metrics.idr.mimir.alertmanager = {
          id = alertmanagerId;
          psk.exec = "printf synthetic-psk";
        };
      }
      (alertmanager alertmanagerId 9094)
      (alertmanager "bbbbbbbbbbbb" 9093)
    ];
    broken = machine "metrics" [
      mimirService
      {
        system.services.metrics.idr.mimir.rules.anonymous.shop.broken.rules = [
          {
            alert = "Broken";
            expr = "up ==";
          }
        ];
      }
    ];
    withReplicas = modules:
      machine "metrics" ([
          mimirService
          {
            system.services.metrics.idr.mimir.replicas = {
              enable = true;
              psk = secret "replicas";
            };
          }
        ]
        ++ modules);
    replicated = withReplicas [
      operations
      {system.services.metrics.idr.mimir.settings.blocks_storage = blocksStorage;}
    ];
    remoteRules = withReplicas [
      {
        system.services.metrics.idr.mimir.settings = {
          common.storage = blocksStorage;
          ruler_storage = {
            backend = "s3";
            s3.bucket_name = "rules";
          };
          server = {
            grpc_listen_port = 9195;
            grpc_listen_network = "tcp6";
          };
          memberlist.bind_port = 7948;
        };
      }
    ];
    incompatible = withReplicas [
      {
        system.services.metrics.idr.mimir.settings = {
          target = "ingester";
          ruler_storage.backend = "filesystem";
          ingester.ring = {
            instance_addr = "::1";
            replication_factor = 1;
          };
          compactor.sharding_ring.kvstore.store = "inmemory";
          server.grpc_listen_port = 7946;
          memberlist.advertise_port = 7947;
        };
      }
    ];
    incompleteS3 = withReplicas [
      {
        system.services.metrics.idr.mimir.settings = {
          common.storage.backend = "s3";
          blocks_storage.s3.bucket_name = "blocks";
          ruler_storage = {
            backend = "s3";
            s3.endpoint = "s3.example.test";
          };
        };
      }
    ];
    replica = service replicated;
    replicaRing = {
      instance_interface_names = ["idr-mesh"];
      instance_enable_ipv6 = true;
      kvstore.store = "memberlist";
    };
    rulesOf = config: (service config).configData.rules.source;
    refusedRules = pkgs.testers.testBuildFailure (rulesOf broken);

    unit = config: config.systemd.services.metrics.serviceConfig;
    # The unit's own command that writes Mimir's configuration.
    render = config: lib.findFirst (lib.hasInfix "idr-render-settings") null (unit config).ExecStartPre;
    checked = config: (service config).configData."config-checked".source;
    mimir = lib.getExe' pkgs.mimir "mimir";
    jq = lib.getExe pkgs.jq;
    ring = {
      instance_addr = "::1";
      kvstore.store = "inmemory";
    };
  in {
    checks.mimir-evaluation = assert failed plain == [];
    assert (service plain).idr.mimir.settings
    == {
      target = "all";
      usage_stats.enabled = false;
      ingester.ring =
        ring
        // {
          replication_factor = 1;
          min_ready_duration = "0s";
        };
      distributor.ring = ring;
      compactor.sharding_ring = ring;
      store_gateway.sharding_ring = ring // {replication_factor = 1;};
      query_scheduler.ring = ring;
      querier.ring = ring;
      frontend.address = "::1";
      ruler = {
        inherit ring;
        poll_interval = "1m";
      };
      ruler_storage = {
        backend = "local";
        local.directory = "/etc/system-services/metrics/rules";
      };
      limits = {
        out_of_order_time_window = "1800s";
        max_global_series_per_user = 0;
        ingestion_rate = 1000000;
        max_global_exemplars_per_user = 100000;
      };
    };
    assert (service plain).configData.rules.path == "/etc/system-services/metrics/rules";
    assert plain.environment.etc."system-services/metrics/rules".source == rulesOf plain;
    # Rules: equal groups of two machines are one; the unit and the settings
    # stay as they are, as the ruler reads the rules again by itself.
    assert failed ruled == [];
    assert (service ruled).idr.mimir.rules.anonymous.shop == {inherit availability;};
    assert ruled.systemd.units."metrics.service".unit == plain.systemd.units."metrics.service".unit;
    assert (service ruled).idr.mimir.settings == (service plain).idr.mimir.settings;
    assert throws (service (machine "metrics" [mimirService (delivered "edge" availability) (delivered "core" (availability // {interval = "1m";}))])).idr.mimir.rules;
    assert refuses (machine "metrics" [mimirService {system.services.metrics.idr.mimir.rules.".."."a/b".x.rules = [];}]) "idr.mimir.rules of service metrics has tenants or namespaces that cannot be the names of its directories and files: .., ...a/b.";
    assert refuses (bucketed []) ''idr.mimir.rules of service metrics has rules that Mimir would not read. They are in /etc/system-services/metrics/rules, which Mimir reads only with ruler_storage.backend = "local" and ruler_storage.local.directory = "/etc/system-services/metrics/rules" in idr.mimir.settings.'';
    assert failed (bucketed [{system.services.metrics.idr.mimir.rules = lib.mkForce {};}]) == [];
    assert lib.all (c: failed c == [] && (service c).idr.mimir.rules == {}) [
      (hostRuler {} {backend = "s3";})
      (hostRuler {IdrFilesystemInodesLow.enable = false;} {local.directory = "/custom-rules";})
    ];
    assert refuses (hostRuler {IdrFilesystemSpaceLow.for = "20m";} {backend = "s3";}) "has rules that Mimir would not read";
    # The Alertmanager: Mimir reaches it, and its service lets Mimir in.
    assert failed alerting == [];
    assert (service alerting).idr.mimir.settings.limits.ruler_alertmanager_client_config.alertmanager_url == "dns+http://${alertmanagerId}.mesh:9093";
    assert (service alerting).idr.mesh.peers.${alertmanagerId}.psk.source.exec == "printf synthetic-psk";
    assert lib.attrNames alerting.system.services."alerts-${alertmanagerId}".idr.mesh.peers == ["cccccccccccc"];
    assert alerting.system.services."alerts-${alertmanagerId}".idr.mesh.peers.cccccccccccc.activeInbound
    == [
      {
        proto = "tcp";
        port = 9093;
      }
    ];
    assert refuses misdirected "The idr.mimir.alertmanager of Mimir's service cccccccccccc sends alerts to port 9093, but idr.alertmanager.port of the service ${alertmanagerId} that imports its module is 9094.";
    assert refuses misdirected "The service with mesh ID bbbbbbbbbbbb in mesh fd00:1234:5678 imports the idr.mimir.alertmanager.module of Mimir's service cccccccccccc, whose id is ${alertmanagerId} in mesh fd00:1234:5678.";
    assert misdirected.system.services."alerts-bbbbbbbbbbbb".idr.mesh.peers == {};
    assert (unit plain).Type == "notify" && (unit plain).TimeoutStartSec == "infinity";
    assert (unit plain).DynamicUser && (unit plain).StateDirectory == "mimir-metrics" && (unit plain).WorkingDirectory == "/var/lib/mimir-metrics";
    assert (unit plain).UMask == "0077" && (unit plain).LoadCredential == [];
    assert lib.hasSuffix ''"-config.file=/run/mimir-metrics/config.json"'' (lib.head (unit plain).ExecStart);
    assert (service plain).idr.stateDirectories.default == "/var/lib/private/mimir-metrics";
    # Nothing reaches Mimir until a module declares it.
    assert (service plain).idr.mesh.peers == {};
    assert !(service plain).idr.mesh.rolling.enable;
    assert (service plain).idr.mesh.healthChecks.ready.http.path == "/ready" && (service plain).idr.mesh.healthChecks.ready.http.port == 8080;
    assert (service plain).idr.telemetry.metrics.mimir.tcp.port == 8080 && (service plain).idr.telemetry.metrics.mimir.format == "prometheus";
    # Two machines' sink modules: one entry, the larger buffer.
    assert failed fleet == [];
    assert (service fleet).idr.mimir.collectors.${collectors}.ports == [8080];
    assert lib.sort lib.lessThan (service fleet).idr.mimir.collectors.${collectors}.buffers == [3600 21600];
    assert (service fleet).idr.mimir.settings.limits.out_of_order_time_window == "23400s";
    # Upstream's default of 13h covers it, but not a buffer of over 10h.
    assert !((service fleet).idr.mimir.settings.limits ? query_ingesters_within);
    assert failed buffered == [];
    assert (service fleet).idr.mimir.settings.limits.max_global_series_per_user == 2000000;
    # Mimir's alerts on itself need a collector on its machine, whose sink
    # delivers them. They depend on no other setting than their own overrides.
    assert !((service plain).idr.telemetry.alerts ? idr-mimir);
    assert promql.tested "metrics" (service fleet) {idr-mimir.group.rules = ownAlerts fleet;};
    assert ownAlerts buffered
    == map (rule: rule // lib.optionalAttrs (rule.alert == "IdrMimirSamplesRejected") {for = "3600s";})
    (lib.filter (rule: rule.alert != "IdrMimirQueriesSlow") (ownAlerts fleet));
    # Each machine's module lists the port; the mesh's firewall takes it once.
    assert lib.unique (service fleet).idr.mesh.peers.${collectors}.activeInbound
    == [
      {
        proto = "tcp";
        port = 8080;
      }
    ];
    # The secret is a credential of the unit, which restarts when it changes.
    assert lib.any (lib.hasSuffix ":/run/test-secrets/s3") (unit fleet).LoadCredential;
    assert lib.elem "test-s3-restart.target" (service fleet).idr.secrets-restarts;
    assert render fleet != null;
    assert failed replicated == [];
    assert replica.idr.mesh.rolling.enable;
    assert replica.idr.mesh.healthChecks == (service plain).idr.mesh.healthChecks;
    assert lib.attrNames replica.idr.mesh.peers == ["cccccccccccc"];
    assert replica.idr.mesh.peers.cccccccccccc.psk == secret "replicas";
    assert lib.elem (secret "replicas") replica.idr.secrets-used;
    assert replica.idr.mesh.peers.cccccccccccc.activeInbound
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
    assert replica.idr.mimir.settings.memberlist
    == {
      bind_addr = ["::"];
      join_members = ["dns+cccccccccccc.mesh:7946"];
      max_join_retries = 1;
      rejoin_interval = "5s";
    };
    assert replica.idr.mimir.settings.ingester.ring
    == replicaRing
    // {
      replication_factor = 3;
      min_ready_duration = "0s";
    };
    assert replica.idr.mimir.settings.store_gateway.sharding_ring == replicaRing // {replication_factor = 3;};
    assert replica.idr.mimir.settings.compactor.sharding_ring == replicaRing;
    assert replica.idr.mimir.settings.ruler.ring == replicaRing;
    assert replica.idr.mimir.settings.ruler_storage == (service plain).idr.mimir.settings.ruler_storage;
    assert replica.idr.mimir.settings.blocks_storage.tsdb.flush_blocks_on_shutdown;
    assert (unit replicated).TimeoutStopSec == "15min";
    assert failed remoteRules == [];
    assert (service remoteRules).idr.mimir.settings.memberlist.join_members == ["dns+cccccccccccc.mesh:7948"];
    assert (service remoteRules).idr.mesh.peers.cccccccccccc.activeInbound
    == [
      {
        proto = "tcp";
        port = 7948;
      }
      {
        proto = "tcp";
        port = 9195;
      }
    ];
    assert refuses incompatible "idr.mimir.settings.blocks_storage of service metrics must use object storage";
    assert refuses incompatible "idr.mimir.settings.ruler_storage of service metrics must use local rule files or object storage";
    assert refuses incompatible "idr.mimir.settings.target of service metrics must include all";
    assert refuses incompatible "idr.mimir.settings.compactor.sharding_ring of service metrics needs a shared kvstore";
    assert refuses incompatible "idr.mimir.settings.ingester.ring of service metrics needs a reachable instance_addr";
    assert refuses incompatible "idr.mimir.settings.ingester.ring.replication_factor of service metrics must be at least two";
    assert refuses incompatible "Mimir of service metrics needs distinct HTTP, gRPC and memberlist ports";
    assert refuses incompatible "idr.mimir.settings.memberlist of service metrics must advertise bind_port";
    assert refuses incompleteS3 "idr.mimir.settings.blocks_storage of service metrics needs an S3 endpoint and bucket_name";
    assert refuses incompleteS3 "idr.mimir.settings.ruler_storage of service metrics needs an S3 endpoint and bucket_name";
    assert refuses refused "idr.mimir.settings.server.http_listen_port of service metrics: idr sets it from idr.mimir.port.";
    assert refuses refused "idr.mimir.settings.server.http_path_prefix of service metrics:";
    assert refuses refused "idr.mimir.port of service metrics, 9095, is also Mimir's gRPC port";
    assert refuses refused "the collectors ${collectors} send to port 8080, but Mimir listens on idr.mimir.port 9095";
    # The machines' sinks disagree on the port.
    assert refuses (withCollectors (machine "edge" [(collector "1h") {system.services.alloy.idr.alloy.sinks.metrics.port = 9009;}]) []) "the collectors ${collectors} send to port 9009 and 8080, but Mimir listens on idr.mimir.port 8080.";
      pkgs.runCommand "mimir-evaluation" {alerts = promql.verification fleet;} ''
        # Mimir's own check of the configurations, with placeholders.
        test -e ${checked plain}
        test -e ${checked fleet}
        test -e ${checked buffered}
        test -e ${checked replicated}
        test -e ${checked remoteRules}
        test -x ${lib.head replica.process.argv}
        set -- ${render remoteRules}
        ${jq} --exit-status '.memberlist.advertise_port == 7948
          and .frontend.scheduler_address == "[::1]:9195"
          and .frontend_worker.scheduler_address == "[::1]:9195"' "$2" > /dev/null

        set -- ${render buffered}
        ${jq} --exit-status '.limits.out_of_order_time_window == "88200s"
          and .limits.query_ingesters_within == "99000s"' "$2" > /dev/null

        # The start step writes the secret from the unit's credential, without
        # its trailing newline; the store holds a reference to it only.
        mkdir credentials
        ${lib.concatMapStrings (entry: ''
            printf 'synthetic-s3-key\n' > credentials/${lib.head (lib.splitString ":" entry)}
          '')
          (unit fleet).LoadCredential}
        CREDENTIALS_DIRECTORY=$PWD/credentials ${lib.replaceStrings ["/run/mimir-metrics/config.json"] ["fleet.json"] (render fleet)}
        set -- ${render fleet}
        ${jq} --exit-status '.blocks_storage.s3.secret_access_key | has("@idr-secret@")' "$2" > /dev/null
        if grep --quiet synthetic "$2"; then exit 1; fi
        ${jq} --exit-status '.blocks_storage.s3.secret_access_key == "synthetic-s3-key"
          and .server == {http_listen_address: "::", http_listen_port: 8080}
          and .limits.out_of_order_time_window == "23400s"' fleet.json > /dev/null
        ${mimir} -config.file=fleet.json -modules > /dev/null

        # The ruler's directory: a file for each tenant and namespace, named
        # as the namespace, with its groups sorted by name; empty without
        # rules. mimirtool refuses an expression that Mimir cannot parse.
        test -z "$(ls -A ${rulesOf plain})"
        test "$(cd ${rulesOf ruled} && find . -type f | sort | tr '\n' ' ')" = "./anonymous/operations ./anonymous/shop ./team-b/ops.latency "
        ${jq} --exit-status '.groups == [{name: "availability", interval: "30s", rules: [{alert: "ShopDown", expr: "up{source=\"shop\"} == 0", for: "5m"}]}]' ${rulesOf ruled}/anonymous/shop > /dev/null
        ${jq} --exit-status 'any(.groups[]; .name == "idr-mimir")' ${rulesOf fleet}/anonymous/metrics > /dev/null
        grep --quiet 'could not parse expression' ${refusedRules}/testBuildFailure.log
        touch "$out"
      '';
  };
}
