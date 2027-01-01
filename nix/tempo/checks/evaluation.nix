# Evaluated only, and built without a machine: the settings that Tempo gets,
# what the collectors' sink modules add to them, and the mistakes that
# evaluation refuses. Tempo verifies the settings as the unit writes them,
# with a synthetic secret in place of the machine's. The alerts on Tempo's own
# metrics, which promtool tests.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    collector = "a110c0000001";
    machine = hostName: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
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
    traces = modules: {
      system.services.traces = {
        imports = [top.self.modules.service.tempo] ++ modules;
        idr.mesh.id = "7e3900000001";
      };
    };
    # The machine's collector, whose sink sends traces to Tempo.
    sending = buffer: {
      imports = [top.self.modules.nixos.alloy];
      system.services.alloy = {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = collector;
        idr.alloy.routes = [{to = ["traces"];}];
        idr.alloy.sinks.traces = {
          kind = "tempo";
          id = "7e3900000001";
          psk.exec = "printf psk";
          inherit buffer;
        };
      };
    };
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);
    service = config: config.system.services.traces;
    unit = config: config.systemd.services.traces;
    settingsFile = config: (service config).configData."settings.json".source;
    render = config: lib.findFirst (lib.hasInfix "idr-render-settings") null (unit config).serviceConfig.ExecStartPre;

    plain = machine "tempo-test" [
      (traces [])
      {
        idr.network.namespaces.local = {};
        system.services.local = {
          imports = [top.self.modules.service.tempo];
          idr.network.join = "local";
        };
      }
    ];
    other = machine "app-1" [(sending "1h")];
    # Tempo on a machine that runs the collector too, with the sink modules
    # of both machines.
    fed = machine "tempo-test" [
      (sending "6h")
      ({config, ...}:
        traces (top.idr-lib.alloy.sinkModules {
            service = "alloy";
            sink = "traces";
          } {
            self = {inherit config;};
            other.config = other;
          }
          ++ [
            ({config, ...}: {
              idr.secrets.s3-key.exec = "printf unused";
              idr.tempo.settings = {
                storage.trace = {
                  backend = "s3";
                  s3 = {
                    bucket = "traces";
                    endpoint = "s3.example.com";
                    access_key = "tempo";
                    secret_key = config.idr.secrets.s3-key;
                  };
                };
                backend_worker.finish_on_shutdown_timeout = "30s";
                stream_over_http_enabled = null;
              };
            })
          ]))
    ];
    s3Key = (service fed).idr.secrets.s3-key;
    # Tempo behind its gateway, which takes the traces over gRPC.
    gatewayId = "7e3900000011";
    throughGateway =
      [{idr.tempo.gateway.id = gatewayId;}]
      ++ top.idr-lib.alloy.sinkModules {
        service = "alloy";
        sink = "traces";
      } {
        other.config = machine "app-1" [
          (sending "1h")
          {system.services.alloy.idr.alloy.sinks.traces.id = lib.mkForce gatewayId;}
        ];
      };
    gated = machine "tempo-test" [(traces throughGateway)];
    gateway = (service gated).services.gateway;
    # The name under which the unit loads it.
    credential = lib.head (lib.splitString ":" (lib.head (unit fed).serviceConfig.LoadCredential));
    refused = machine "tempo-test" [
      (traces [
        {
          idr.tempo = {
            port = 3101;
            settings = {
              server.http_listen_port = 9000;
              distributor.receivers.otlp.protocols.grpc.endpoint = "[::]:4319";
              internal_server.http_listen_port = 3102;
            };
            collectors.${collector}.ports = [4318];
          };
          idr.telemetry.traces.self = {};
        }
      ])
    ];

    backendId = "7e3900000002";
    kafkaId = "4b61666b6101";
    replicatedWith = extra: modules:
      machine "tempo-test" (extra
        ++ [
          (traces ([
              ({config, ...}: {
                idr.secrets.replica-psk.exec = "printf psk";
                idr.tempo = {
                  replicas = {
                    enable = true;
                    inherit backendId;
                    psk = config.idr.secrets.replica-psk;
                    gossipPort = 7956;
                    # Kafka, which the replicas and the backend each reach.
                    kafka = {
                      id = kafkaId;
                      psk.exec = "printf psk";
                    };
                  };
                  settings = {
                    storage.trace = {
                      backend = "s3";
                      s3 = {
                        endpoint = "s3.example.com";
                        bucket = "traces";
                      };
                    };
                  };
                };
              })
            ]
            ++ modules))
        ]);
    replicated = replicatedWith [];
    ha = replicated [];
    # Its gateway, ready while the distributor takes pushes.
    gatedHa = replicated throughGateway;
    broken = replicated [
      {
        idr.tempo.settings = {
          storage.trace.backend = lib.mkForce "local";
          storage.trace.s3.endpoint = lib.mkForce "5e5e00000001.mesh:7480";
          ingest.kafka.address = lib.mkForce null;
          live_store.ring.kvstore.store = "inmemory";
          target = "all";
          memberlist.abort_if_cluster_fast_join_fails = true;
        };
      }
    ];
    haService = service ha;
    # The brokers, with what Tempo declares for them.
    brokersMachine = machine "kafka" [
      {
        system.services.kafka = {
          imports = [top.self.modules.service.kafka haService.idr.tempo.replicas.kafka.module];
          idr.mesh.id = kafkaId;
          idr.kafka.clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
        };
      }
    ];
    brokers = brokersMachine.system.services.kafka.idr.kafka;
    backend = haService.services.backend;
    tcp = port: {
      proto = "tcp";
      inherit port;
    };
    childrenFiles = lib.escapeShellArgs (
      lib.filter lib.isDerivation (ha.systemd.services.traces.restartTriggers ++ ha.systemd.services.traces-backend.restartTriggers)
    );

    # Machines with a collector: a single instance beside one with overrides,
    # and replicas with their backend.
    withCollector = lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;};
    testing = groups: lib.modules.importApply ./alert-tests.nix {inherit groups;};
    monitored = machine "tempo-test" [
      withCollector
      (traces [(testing ["idr-tempo" "idr-tempo-scheduler"])])
      {
        system.services.adjusted = {
          imports = [top.self.modules.service.tempo];
          idr.telemetry.alerts = {
            idr-tempo.rules = {
              IdrTempoQueriesFailing.for = "30m";
              IdrTempoQueriesSlow.enable = false;
            };
            idr-tempo-scheduler.enable = false;
          };
        };
      }
    ];
    monitoredHa = replicatedWith [withCollector] [
      (testing ["idr-tempo"])
      {services.backend.imports = [(testing ["idr-tempo-scheduler" "idr-tempo-block-builder"])];}
    ];
    # The groups as the rulers get them, with their enabled rules.
    alertGroups = config: source:
      lib.filterAttrs (name: _: lib.hasPrefix "idr-tempo" name)
      config.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.${source}.alerts;
    alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) (alertGroups monitored source).idr-tempo.group.rules);
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
    tested = config: source: declared: promql.tested source declared (alertGroups config source);

    tempo = lib.getExe' (service fed).idr.tempo.package "tempo";
  in {
    checks.tempo-evaluation =
      # The defaults of a single instance in its state directory.
      assert failed plain == [];
      assert !plain.system.services.local.idr.mesh.enable;
      assert plain.system.services.local.idr.mesh.healthChecks == {};
      assert (service plain).idr.tempo.settings
      == {
        stream_over_http_enabled = true;
        multitenancy_enabled = true;
        server = {
          grpc_listen_address = "127.0.0.1";
          register_instrumentation = false;
        };
        storage.trace = {
          backend = "local";
          local.path = "/var/lib/tempo-traces/blocks";
          wal.path = "/var/lib/tempo-traces/wal";
        };
        live_store = {
          wal.path = "/var/lib/tempo-traces/live-store/traces";
          shutdown_marker_dir = "/var/lib/tempo-traces/live-store/shutdown-marker";
        };
        backend_scheduler.local_work_path = "/var/lib/tempo-traces/scheduler";
        backend_worker.finish_on_shutdown_timeout = "5s";
        usage_report.reporting_enabled = false;
        distributor.receivers.otlp.protocols.grpc.max_recv_msg_size_mib = 16;
        overrides.defaults.ingestion.max_traces_per_user = 0;
      };
      assert let
        config = (unit plain).serviceConfig;
      in
        config.Type
        == "exec"
        && config.TimeoutStartSec == "infinity"
        && config.DynamicUser
        && config.User == "tempo-traces"
        && config.StateDirectory == "tempo-traces"
        && config.WorkingDirectory == "/var/lib/tempo-traces"
        && lib.elem "tempo-traces" (lib.toList config.RuntimeDirectory)
        && config.UMask == "0077"
        && config.LoadCredential == []
        && lib.hasInfix "\"-config.file=/run/tempo-traces/config.json\"" (lib.head config.ExecStart)
        && lib.hasSuffix " /run/tempo-traces/config.json" (render plain)
        && lib.hasSuffix " Tempo http://127.0.0.1:3200/ready" config.ExecStartPost;
      assert (service plain).idr.stateDirectories.default == "/var/lib/private/tempo-traces";
      assert (service plain).idr.mesh.healthChecks.ready.http.port == 3200 && (service plain).idr.mesh.healthChecks.ready.http.path == "/ready";
      # Its own telemetry, from the port that serves nothing else; no OTLP
      # endpoint, which would listen on Tempo's port.
      assert let
        telemetry = (service plain).idr.telemetry;
      in
        telemetry.metrics.tempo.format
        == "prometheus"
        && telemetry.metrics.tempo.tcp.address == "127.0.0.1"
        && telemetry.metrics.tempo.tcp.port == 3101
        && telemetry.profiles.tempo.tcp.port == 3101
        && telemetry.traces == {}
        && telemetry.otlp.grpc == null;
      # Nothing is reachable until a sink or datasource module says so.
      assert (service plain).idr.mesh.peers == {} && (service plain).idr.network.published == [];
      # Two machines' sink modules: one collector, which reaches the OTLP
      # port, and the larger buffer and a half hour.
      assert failed fed == [];
      assert lib.attrNames (service fed).idr.tempo.collectors == [collector];
      assert (service fed).idr.tempo.collectors.${collector}.ports == [4317];
      assert lib.sort lib.lessThan (service fed).idr.tempo.collectors.${collector}.buffers == [3600 21600];
      assert (service fed).idr.tempo.settings.live_store.wal.ingestion_time_range_slack == "23400s";
      assert lib.attrNames (service fed).idr.mesh.peers == [collector];
      assert lib.unique (service fed).idr.mesh.peers.${collector}.activeInbound
      == [
        {
          proto = "tcp";
          port = 4317;
        }
      ];
      # The secret reaches Tempo as a credential.
      assert (unit fed).serviceConfig.LoadCredential == ["${credential}:${s3Key.path}"];
      assert (service fed).idr.secrets-used == [s3Key];
      assert (service fed).idr.secrets-restarts == [s3Key.restartTarget];
      # Mistakes.
      assert refuses refused "idr.tempo.settings of service traces sets distributor.receivers.otlp.protocols.grpc.endpoint, internal_server.http_listen_port, server.http_listen_port: idr sets the listeners";
      assert refuses refused "receives traces on otlpPort 4317, but the sinks of collectors a110c0000001 send to port 4318";
      assert refuses refused "Listeners of service traces share a port, so Tempo cannot start: idr.tempo.port and the internal server on 3101; idr.telemetry.otlp.grpcPort and idr.tempo.otlpPort on 4317.";
      # The gateway reaches the OTLP port, and the HTTP port for readiness.
      assert failed gated == [];
      assert map (entry: entry.port) (service gated).idr.mesh.peers.${gatewayId}.activeInbound == [3200 4317];
      assert gateway.idr.mesh.healthChecks.backend.http.port == 3200;
      assert (lib.head gateway.idr.envoy.resources.clusters).typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions".explicit_http_config == {http2_protocol_options = {};};
      assert map (route: route.match.path) (lib.filter (route: route ? route) (lib.head (lib.head gateway.idr.envoy.resources.routes).virtual_hosts).routes) == ["/opentelemetry.proto.collector.trace.v1.TraceService/Export"];
      assert (lib.head (lib.head (lib.head gateway.idr.envoy.resources.routes).virtual_hosts).routes).match.grpc == {};
      assert refuses (replicated (throughGateway ++ [{idr.tempo.settings.multitenancy_enabled = null;}])) "idr.tempo.settings.multitenancy_enabled must be enabled";
      assert failed gatedHa == [];
      assert map (entry: entry.port) (service gatedHa).idr.mesh.peers.${gatewayId}.activeInbound == [4317];
      assert (service gatedHa).services.gateway.idr.mesh.healthChecks.backend.http == null;
      assert (service gatedHa).services.gateway.idr.mesh.healthChecks.backend.tcp
      == {
        host = "7e3900000001.mesh";
        port = 4317;
      };
      assert failed ha == [];
      assert haService.idr.mesh.rolling.enable && !haService.idr.mesh.singleton.enable;
      # Object storage on the mesh and brokers at their default address are
      # waited for.
      assert let
        liveStore = config: toString config.systemd.services.traces-live-store.serviceConfig.ExecStart;
      in
        lib.hasInfix " run ${kafkaId} " (liveStore ha) && lib.hasInfix " run 5e5e00000001 " (liveStore broken);
      assert (unit ha).serviceConfig.Type == "notify" && (unit ha).serviceConfig.NotifyAccess == "all";
      assert backend.idr.mesh.singleton.enable && !backend.idr.mesh.rolling.enable;
      assert lib.elem haService.idr.tempo.replicas.psk haService.idr.secrets-used;
      assert let
        replica = haService.idr.mesh;
        gossip = map tcp [7956 7957 7958 7959];
        inbound = peer: lib.sort (x: y: x.port < y.port) peer.activeInbound;
      in
        lib.attrNames replica.peers
        == [kafkaId replica.id backendId]
        && inbound replica.peers.${replica.id} == gossip ++ [(tcp 9095)]
        && inbound replica.peers.${backendId} == gossip
        && inbound backend.idr.mesh.peers.${replica.id} == map tcp [7956 9095]
        && lib.attrNames replica.healthChecks == ["backend-worker" "distributor" "live-store" "querier" "ready"]
        && lib.attrNames backend.idr.mesh.healthChecks == ["block-builder" "ready"];
      assert let
        child = ha.systemd.services.traces-live-store;
      in
        !child.restartIfChanged
        && lib.elem "traces.service" child.partOf
        && lib.elem "idr-mesh-drain@traces.service" child.before;
      assert failed brokersMachine == [];
      assert brokers.topics
      == {
        tempo-7e3900000001 = {
          partitions = 1;
          replicationFactor = null;
          config = {};
        };
      };
      assert lib.mapAttrs (_: acl: [acl.principal acl.resource.type acl.resource.name acl.operations]) brokers.acls
      == {
        "7e3900000001/topic" = ["User:7e3900000001" "TOPIC" "tempo-7e3900000001" ["WRITE" "READ" "DESCRIBE"]];
        "7e3900000001/live-store" = ["User:7e3900000001" "GROUP" "tempo-" ["READ"]];
        "${backendId}/topic" = ["User:${backendId}" "TOPIC" "tempo-7e3900000001" ["READ" "DESCRIBE"]];
        "${backendId}/block-builder" = ["User:${backendId}" "GROUP" "block-builder" ["READ"]];
      };
      assert lib.attrNames brokers.clients == ["7e3900000001" backendId];
      assert refuses broken "requires shared object storage";
      assert refuses broken "needs settings.ingest.kafka.address";
      assert refuses broken "needs shared rings";
      assert refuses broken "sets their targets and gRPC bind addresses";
      assert refuses broken "before the mesh publishes its peers";
      assert refuses broken "Service traces reaches 5e5e00000001.mesh, which idr.tempo.settings names";
      assert refuses broken "Service traces-backend reaches 5e5e00000001.mesh, which";
      # Tempo's own alerts, only where a collector runs, each with the process
      # that has its metrics.
      assert !lib.any (lib.hasPrefix "idr-tempo") (lib.concatMap (service: lib.attrNames service.idr.telemetry.alerts) [(service plain) haService backend]);
      assert lib.attrNames (alertGroups monitored "traces") == ["idr-tempo" "idr-tempo-scheduler"];
      assert lib.attrNames (alertGroups monitoredHa "traces") == ["idr-tempo"];
      assert lib.attrNames (alertGroups monitoredHa "traces-backend") == ["idr-tempo-block-builder" "idr-tempo-scheduler"];
      # The names that the rules select as endpoints.
      assert lib.attrNames (service monitored).idr.telemetry.metrics == ["tempo"];
      assert lib.attrNames (service monitoredHa).idr.telemetry.metrics == ["backend-worker" "distributor" "live-store" "querier" "tempo"];
      assert lib.attrNames (service monitoredHa).services.backend.idr.telemetry.metrics == ["block-builder" "tempo"];
      # A ruler takes the group from both kinds of machines only if it is equal.
      assert (alertGroups monitored "traces").idr-tempo == (alertGroups monitoredHa "traces").idr-tempo;
      assert tested monitored "traces" (service monitored);
      assert tested monitoredHa "traces" (service monitoredHa);
      assert tested monitoredHa "traces-backend" (service monitoredHa).services.backend;
      # An operator's definitions replace the defaults.
      assert lib.attrNames (alertGroups monitored "adjusted") == ["idr-tempo"];
      assert (alertRules "adjusted").IdrTempoQueriesFailing.for == "1800s";
      assert lib.attrNames (alertRules "adjusted") == lib.remove "IdrTempoQueriesSlow" (lib.attrNames (alertRules "traces"));
        pkgs.runCommand "tempo-evaluation" {
          nativeBuildInputs = [pkgs.jq];
          alerts = map promql.verification [monitored monitoredHa];
        } ''
          # Envoy validated the gateway's configuration.
          cat ${gateway.configData.generation.source} > /dev/null

          # What idr sets, in the settings that Tempo verified while they were built.
          jq --exit-status '.server.http_listen_address == "::" and .server.http_listen_port == 3200
            and .distributor.receivers.otlp.protocols.grpc.endpoint == "[::]:4317"
            and .internal_server == {enable: true, http_listen_address: "127.0.0.1", http_listen_port: 3101,
              grpc_listen_address: "127.0.0.1", register_instrumentation: true}' ${settingsFile plain}

          # Without secrets, the unit has no credentials and writes the
          # settings as they are.
          env -u CREDENTIALS_DIRECTORY ${lib.replaceStrings ["/run/tempo-traces/config.json"] ["$PWD/plain.json"] (render plain)}
          ${tempo} -config.file=plain.json -config.verify=true -config.verify-errors-only=true
          jq --exit-status --slurp '.[0] == .[1]' plain.json ${settingsFile plain}

          # The settings as the unit writes them, with its credential.
          mkdir credentials
          printf 'synthetic-s3-key\n' > credentials/${credential}
          CREDENTIALS_DIRECTORY=$PWD/credentials ${lib.replaceStrings ["/run/tempo-traces/config.json"] ["$PWD/fed.json"] (render fed)}
          ${tempo} -config.file=fed.json -config.verify=true -config.verify-errors-only=true
          jq --exit-status '.storage.trace.s3.secret_key == "synthetic-s3-key"
            and .live_store.wal.ingestion_time_range_slack == "23400s"
            and .backend_worker.finish_on_shutdown_timeout == "30s"
            and (has("stream_over_http_enabled") | not)' fed.json
          # The store holds the secret's place, not the secret.
          template=${lib.elemAt (lib.splitString " " (render fed)) 1}
          grep --fixed-strings --quiet @idr-secret@ "$template"
          cat "$template" ${settingsFile fed} > stored
          if grep --fixed-strings --quiet synthetic stored; then exit 1; fi

          jq --exit-status '.target == "query-frontend"
            and .server.http_listen_port == 3200
            and .server.grpc_listen_address == "127.0.0.1"
            and .querier.frontend_worker.frontend_address == "127.0.0.1:9095"
            and .backend_worker.backend_scheduler_addr == "dns:///${backendId}.mesh:9095"
            and .ingest.kafka.address == "4b61666b6101.mesh:9092"
            and .ingest.kafka.topic == "tempo-7e3900000001"
            and .ingest.kafka.auto_create_topic_default_partitions == 0
            and .ingest.kafka.auto_create_topic_enabled == false' ${settingsFile ha}
          jq --exit-status '.target == "backend-scheduler"
            and .backend_scheduler.local_work_path == "/run/tempo-traces-backend/scheduler"
            and .server.grpc_listen_address == "idr-mesh"' ${backend.configData."settings.json".source}
          jq --exit-status --slurp '
            (map(.target) | sort == ["backend-worker","block-builder","distributor","live-store","querier"])
            and any(.[] | select(.target == "live-store");
              .memberlist.bind_addr == ["idr-mesh"]
              and .memberlist.bind_port == 7956
              and .memberlist.join_members == ["idr-mesh:7956", "7e3900000001.mesh:7956"]
              and .memberlist.rejoin_seed_nodes == "dns+7e3900000001.mesh:7956"
              and .live_store.ring.instance_id == "idr-mesh-0"
              and .live_store.ring.instance_interface_names == ["idr-mesh"]
              and .live_store.ring.enable_inet6
              and .live_store.partition_ring.kvstore.store == "memberlist")
            and any(.[] | select(.target == "block-builder");
              .block_builder.instance_id == "tempo-0" and .block_builder.partitions_per_instance == 1)' ${childrenFiles}
          touch "$out"
        '';
  };
}
