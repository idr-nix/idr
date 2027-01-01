{
  top,
  lib,
  pkgs,
  cfg,
  mesh,
  unit,
  instance,
  instanceName,
  owned,
  configureProcess,
  at,
  telemetryPort,
}: let
  inherit (lib) mkDefault;
  get = path: at path cfg.settings;
  backendId = cfg.replicas.backendId;
  kafka = cfg.replicas.kafka;
  backendUnit = "${unit}-backend";
  backendInstance = instanceName backendUnit;
  grpcPort = lib.defaultTo 9095 (get ["server" "grpc_listen_port"]);
  gossipBase = cfg.replicas.gossipPort;
  seed = "${mesh.id}.mesh:${toString gossipBase}";
  ring = {
    kvstore.store = mkDefault "memberlist";
    instance_interface_names = mkDefault ["idr-mesh"];
    enable_inet6 = mkDefault true;
  };

  frontend = "query-frontend";
  scheduler = "backend-scheduler";
  replicaComponents = {
    ${frontend}.metrics = telemetryPort;
    distributor = {
      gossip = gossipBase + 1;
      metrics = telemetryPort + 1;
    };
    live-store = {
      gossip = gossipBase;
      metrics = telemetryPort + 2;
    };
    querier = {
      gossip = gossipBase + 2;
      metrics = telemetryPort + 3;
    };
    backend-worker = {
      gossip = gossipBase + 3;
      metrics = telemetryPort + 4;
    };
  };
  backendComponents = {
    ${scheduler}.metrics = telemetryPort;
    block-builder = {
      gossip = gossipBase;
      metrics = telemetryPort + 1;
    };
  };

  builderId = lib.defaultTo "tempo-0" (get ["block_builder" "instance_id"]);
  assignments = lib.defaultTo {} (get ["block_builder" "assigned_partitions"]);
  isPort = value: lib.isInt value && value > 0 && value <= 65535;
  # The mesh services that the settings name as Kafka brokers or object
  # storage, which the replicas and the backend each reach as a peer.
  hostsIn = path:
    lib.concatMap (address: lib.take 1 (lib.defaultTo [] (builtins.match "([0-9a-f]{12})[.]mesh(:[0-9]+)?" (lib.trim address))))
    (lib.concatMap (lib.splitString ",") (lib.filter lib.isString [(get path)]));
  storageHosts = hostsIn ["storage" "trace" "s3" "endpoint"];
  meshHosts = lib.unique (hostsIn ["ingest" "kafka" "address"] ++ storageHosts);
  reachesHosts = owner: peers: let
    missing = lib.filter (id: !(peers ? ${id})) meshHosts;
  in {
    assertion = missing == [];
    message = "Service ${owner} reaches ${lib.concatMapStringsSep ", " (id: "${id}.mesh") missing}, which idr.tempo.settings names for Kafka or object storage, only as its mesh peer: set idr.tempo.replicas.kafka for the brokers, or declare the peer, for the replicas and services.backend each.";
  };
  # What the declared brokers create and grant: the replicas write the topic,
  # and their live-stores read it in a group named after their ring's instance
  # ID without its number, which mesh-address.nu makes tempo-<instance name>-0
  # from the default; the backend's block-builder reads it in Tempo's group
  # block-builder.
  topic = toString (get ["ingest" "kafka" "topic"]);
  liveStoreGroup = let
    id = toString (get ["live_store" "ring" "instance_id"]);
    stem = builtins.match "(.+)-[0-9]+" id;
  in
    if id == "idr-mesh-0"
    then {
      name = "tempo-";
      patternType = "PREFIXED";
    }
    else {
      name =
        if stem == null
        then id
        else lib.head stem;
    };
  kafkaClient = declared:
    lib.optionalAttrs (kafka != null) {
      ${kafka.id} = {inherit (kafka) psk port;} // declared;
    };
  kafkaClients = kafkaClient {
    topics.${topic}.partitions = 1;
    acls = {
      topic = {
        resource = {
          type = "TOPIC";
          name = topic;
        };
        operations = ["WRITE" "READ" "DESCRIBE"];
      };
      live-store = {
        resource = {type = "GROUP";} // liveStoreGroup;
        operations = ["READ"];
      };
    };
  };
  backendKafkaClients = kafkaClient {
    acls = {
      topic = {
        resource = {
          type = "TOPIC";
          name = topic;
        };
        operations = ["READ" "DESCRIBE"];
      };
      block-builder = {
        resource = {
          type = "GROUP";
          name = "block-builder";
        };
        operations = ["READ"];
      };
    };
  };
  meshBrokers = kafka != null && get ["ingest" "kafka" "address"] == "${kafka.id}.mesh:${toString kafka.port}";
  launcher = pkgs.writers.writeNu "idr-tempo-replica" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.curl pkgs.getent])];
  } (builtins.readFile ../mesh/await-peer.nu + builtins.readFile ./replica.nu);
  awaited = target: storageHosts ++ lib.optional (meshBrokers && target == "live-store") kafka.id;
  listenGrpc = target: lib.elem target [frontend "live-store" scheduler];

  # Each process opens the storage WAL even when it only reads the blocklist.
  configure = owner: instance': target: component: let
    listensOnMesh = lib.elem target ["live-store" scheduler];
    wal =
      if owner == backendUnit
      then "/var/lib/${instance'}/wal"
      else lib.defaultTo "/var/lib/${instance'}/wal" (get ["storage" "trace" "wal" "path"]);
    process = configureProcess {
      instance = instance';
      runtimeName =
        if target == frontend || target == scheduler
        then instance'
        else "${instance'}-${target}";
      meshAddress = listensOnMesh || component ? gossip;
      settings = lib.recursiveUpdate cfg.settings (
        owned
        // {
          inherit target;
          server =
            owned.server
            // {
              http_listen_address =
                if target == frontend
                then "::"
                else "127.0.0.1";
              http_listen_port =
                if target == frontend
                then cfg.port
                else 0;
              grpc_listen_address =
                if listensOnMesh
                then "idr-mesh"
                else "127.0.0.1";
              grpc_listen_port =
                if listenGrpc target
                then grpcPort
                else 0;
            };
          internal_server = owned.internal_server // {http_listen_port = component.metrics;};
          storage.trace.wal.path = "${wal}/${target}";
          memberlist =
            if component ? gossip
            then {bind_port = component.gossip;}
            else {
              bind_addr = ["127.0.0.1"];
              bind_port = 0;
              advertise_addr = "";
              advertise_port = 0;
              join_members = [];
              rejoin_seed_nodes = "";
            };
        }
      );
    };
  in
    process
    // lib.optionalAttrs (owner == unit && awaited target != []) {
      argv = ["${launcher}" "run" (lib.concatStringsSep "," (awaited target))] ++ process.argv;
    };

  group = owner: instance': primary: components: let
    processes = lib.mapAttrs (configure owner instance') components;
    main = processes.${primary};
    children = removeAttrs processes [primary];
    ready = port: {
      http = {
        host = "127.0.0.1";
        inherit port;
        path = "/ready";
      };
    };
  in {
    process.argv = main.argv;
    configData."settings.json".source = main.verified;
    idr.secrets-used = main.secrets;
    idr.secrets-restarts = main.restartTargets;
    idr.mesh =
      {
        units = lib.attrNames children;
        healthChecks =
          {
            ready = ready (
              if primary == frontend
              then cfg.port
              else telemetryPort
            );
          }
          // lib.mapAttrs (target: _: ready components.${target}.metrics) children;
      }
      // lib.optionalAttrs (primary == frontend) {
        startupCheck = ["${launcher}" "started" "http://127.0.0.1:${toString cfg.port}/ready"] ++ awaited frontend;
      };
    idr.telemetry = let
      metrics = lib.mapAttrs' (target: component:
        lib.nameValuePair (
          if target == primary
          then "tempo"
          else target
        ) {
          format = "prometheus";
          tcp.port = component.metrics;
        })
      components;
    in {
      inherit metrics;
      profiles = lib.mapAttrs (_: endpoint: {inherit (endpoint) tcp;}) metrics;
    };
    systemd.service = {
      description = "Grafana Tempo ${primary} of ${owner}";
      # Deployment and credential changes restart the workload by its main
      # unit, so none of the components restarts ahead of the mesh turn.
      restartTriggers = lib.concatMap (process: [process.verified] ++ process.argv ++ process.serviceConfig.ExecStartPre) (lib.attrValues children);
      serviceConfig =
        main.serviceConfig
        // {TimeoutStartSec = "infinity";}
        // (
          if primary == frontend
          then {
            Type = "notify";
            # The readiness monitor reports the startup check.
            NotifyAccess = "all";
            # Tempo 3.1.1 waits on an uncancellable blocklist poller on shutdown.
            TimeoutStopSec = "5s";
          }
          else {
            ExecStartPost = top.idr-lib.waitForHttp pkgs "Tempo" "http://127.0.0.1:${toString telemetryPort}/ready";
          }
        );
    };
    systemd.services =
      lib.mapAttrs (target: child: {
        description = "Grafana Tempo ${target} of ${owner}";
        after = ["idr-secrets-for-${owner}.target"];
        before = lib.optional (primary == frontend) "idr-mesh-drain@${owner}.service";
        partOf = ["${owner}.service"];
        restartIfChanged = false;
        serviceConfig =
          child.serviceConfig
          // {
            ExecStart = lib.concatStringsSep " " child.argv;
            TimeoutStopSec =
              if target == "querier"
              then "5s"
              else "90s";
          };
      })
      children;
  };

  tcp = port: {
    proto = "tcp";
    inherit port;
  };
  replicaGossip = lib.filterAttrs (_: component: component ? gossip) replicaComponents;
  replicaGossipInbound = lib.mapAttrs (_: component: tcp component.gossip) replicaGossip;
  occupied =
    [cfg.port cfg.otlpPort grpcPort]
    ++ map (component: component.metrics) (lib.attrValues replicaComponents)
    ++ map (component: component.gossip) (lib.attrValues replicaGossip);
in {
  inherit kafkaClients;
  assertions = [
    {
      assertion = !mesh.singleton.enable && backendId != mesh.id;
      message = "idr.tempo.replicas of service ${unit} needs independent mesh instances and a distinct backendId.";
    }
    {
      assertion = lib.elem (get ["storage" "trace" "backend"]) ["s3" "gcs" "azure"];
      message = "idr.tempo.replicas of service ${unit} requires shared object storage in settings.storage.trace.";
    }
    {
      assertion = lib.all (path: !lib.elem (get (["ingest" "kafka"] ++ [path])) [null ""]) ["address" "topic"];
      message = "idr.tempo.replicas of service ${unit} needs settings.ingest.kafka.address and a Kafka topic.";
    }
    {
      assertion = get ["target"] == frontend && get ["server" "grpc_listen_address"] == null;
      message = "idr.tempo.replicas of service ${unit} runs Tempo's components separately and sets their targets and gRPC bind addresses.";
    }
    {
      assertion = get ["memberlist" "bind_port"] == null;
      message = "idr.tempo.replicas of service ${unit} sets the memberlist ports from replicas.gossipPort.";
    }
    {
      assertion = lib.all (path: !lib.elem (get (path ++ ["kvstore" "store"])) ["inmemory" ""]) [
        ["live_store" "ring"]
        ["live_store" "partition_ring"]
        ["distributor" "ring"]
        ["backend_worker" "ring"]
      ];
      message = "idr.tempo.replicas of service ${unit} needs shared rings. A process-local ring cannot join its peers.";
    }
    {
      assertion =
        !(get ["memberlist" "abort_if_cluster_join_fails"] == true || get ["memberlist" "abort_if_cluster_fast_join_fails"] == true)
        && get ["memberlist" "randomize_node_name"] != false;
      message = "idr.tempo.replicas of service ${unit} needs distinct memberlist node names and must be able to start before the mesh publishes its peers.";
    }
    {
      assertion =
        builtins.match ".+-0" (lib.defaultTo "" (get ["live_store" "ring" "instance_id"]))
        != null
        && lib.elem (get ["live_store" "ring" "instance_port"]) [null 0 grpcPort]
        && (
          if assignments == {}
          then builtins.match ".+-0" builderId != null && get ["block_builder" "partitions_per_instance"] == 1
          else (assignments.${builderId} or []) == [0]
        );
      message = "idr.tempo.replicas of service ${unit} needs every live-store and the fenced block-builder on Kafka partition 0, with the live-store gRPC address on server.grpc_listen_port.";
    }
    (reachesHosts unit mesh.peers)
    {
      assertion = lib.all isPort occupied && lib.allUnique occupied;
      message = "Tempo replica listeners of service ${unit} need distinct TCP ports for the API, OTLP, live-store gRPC, component telemetry and memberlist.";
    }
  ];

  defaults = {
    target = mkDefault frontend;
    ingest.kafka =
      {
        topic = mkDefault "tempo-${mesh.id}";
        # Tempo would otherwise set num.partitions for every topic of the
        # cluster, where it creates its own.
        auto_create_topic_default_partitions = mkDefault 0;
      }
      // lib.optionalAttrs (kafka != null) {
        address = mkDefault "${kafka.id}.mesh:${toString kafka.port}";
        # The brokers create the declared topic.
        auto_create_topic_enabled = mkDefault false;
      };
    memberlist = {
      bind_addr = mkDefault ["idr-mesh"];
      join_members = mkDefault ["idr-mesh:${toString gossipBase}" seed];
      max_join_retries = mkDefault 1;
      rejoin_interval = mkDefault "5s";
      rejoin_seed_nodes = mkDefault "dns+${seed}";
    };
    distributor.ring = ring;
    live_store = {
      ring =
        ring
        // {
          instance_id = mkDefault "idr-mesh-0";
          heartbeat_timeout = mkDefault "15s";
        };
      partition_ring.kvstore.store = mkDefault "memberlist";
      remove_owner_on_shutdown = mkDefault true;
    };
    querier.frontend_worker.frontend_address = mkDefault "127.0.0.1:${toString grpcPort}";
    backend_worker = {
      backend_scheduler_addr = mkDefault "dns:///${backendId}.mesh:${toString grpcPort}";
      ring =
        ring
        // {
          instance_addr = mkDefault "idr-mesh";
          instance_id = mkDefault "idr-mesh";
          wait_stability_min_duration = mkDefault "0s";
        };
    };
    # The elected instance must load the last cache from S3, as the cache
    # left on this machine on a previous election may be older.
    backend_scheduler.local_work_path = mkDefault "/run/${backendInstance}/scheduler";
    block_builder = {
      instance_id = mkDefault "tempo-0";
      partitions_per_instance = mkDefault 1;
      wal.path = mkDefault "/var/lib/${backendInstance}/block-builder";
    };
  };

  service = group unit instance frontend replicaComponents;
  meshConfig = {
    instanceName = mkDefault {generate = true;};
    rolling.enable = mkDefault true;
    peers = {
      ${mesh.id} = {
        inherit (cfg.replicas) psk;
        inbound = replicaGossipInbound // {grpc = tcp grpcPort;};
      };
      ${backendId} = {
        inherit (cfg.replicas) psk;
        inbound = replicaGossipInbound;
      };
    };
  };
  backend = {
    config,
    options,
    ...
  }: {
    imports = [
      top.self.modules.service.preset
      top.self.modules.service.mesh
      top.self.modules.service.telemetry
      top.self.modules.service.kafka-client
      (lib.modules.importApply ./alerts.nix {
        unit = backendUnit;
        groups = ["idr-tempo-scheduler" "idr-tempo-block-builder"];
      })
    ];
    config = lib.mkMerge [
      (group backendUnit backendInstance scheduler backendComponents)
      {
        assertions = [(reachesHosts backendUnit config.idr.mesh.peers)];
        idr.kafkaClients = backendKafkaClients;
        idr.mesh = {
          id = backendId;
          inherit (mesh) etcd;
          singleton.enable = true;
          peers.${mesh.id} = {
            inherit (cfg.replicas) psk;
            inbound = {
              grpc = tcp grpcPort;
              gossip = tcp gossipBase;
            };
          };
        };
      }
      (lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories.default = "/var/lib/private/${backendInstance}";
      })
    ];
  };
}
