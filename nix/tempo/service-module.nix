top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  cfg = config.idr.tempo;
  mesh = config.idr.mesh;
  replicated = mesh.enable && cfg.replicas.enable;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  tempo = lib.getExe' cfg.package "tempo";

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."settings.json".path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instanceName = name:
    top.idr-lib.boundedName {
      prefix = "tempo-";
      inherit name;
    };
  instance = instanceName unit;
  state = "/var/lib/${instance}";

  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(top.idr-lib.isSecret value);
  at = path: value:
    if path == []
    then value
    else if isObject value && value ? ${lib.head path}
    then at (lib.tail path) value.${lib.head path}
    else null;

  # Tempo's internal server: readiness, metrics and profiles, without its API.
  telemetryPort = 3101;
  # What idr sets: the listeners of the mesh's peers, from its options, and
  # the one of the machine's collector.
  owned = {
    server = {
      http_listen_address = "::";
      http_listen_port = cfg.port;
    };
    distributor.receivers.otlp.protocols.grpc.endpoint = "[::]:${toString cfg.otlpPort}";
    internal_server = {
      enable = true;
      http_listen_address = "127.0.0.1";
      http_listen_port = telemetryPort;
      # Its gRPC server, which serves nothing, listens on a random port.
      grpc_listen_address = "127.0.0.1";
      register_instrumentation = true;
    };
  };
  ownedSet = lib.filter (path: at path cfg.settings != null) (lib.collect lib.isList (lib.mapAttrsRecursive (path: _: path) owned));

  configureProcess = import ./process.nix {inherit top lib pkgs tempo;};
  single = configureProcess {
    inherit instance;
    settings = lib.recursiveUpdate cfg.settings owned;
  };
  replicas = import ./replicas.nix {
    inherit top lib pkgs cfg mesh unit instance instanceName owned configureProcess at telemetryPort;
  };

  buffers = lib.concatMap (collector: collector.buffers) (lib.attrValues cfg.collectors);
  # A block's time range reaches at most this far from when its spans
  # arrived, so that a search over their own time finds the spans that a
  # collector sends late, after an outage.
  slack = lib.mkIf (buffers != []) (mkDefault "${toString (lib.foldl' lib.max 0 buffers + 1800)}s");
  wrongPorts = lib.filterAttrs (_: collector: lib.any (port: port != cfg.otlpPort) collector.ports) cfg.collectors;

  # Whether the service's own telemetry has an OTLP endpoint, which listens
  # in Tempo's namespace.
  pushes = lib.any (declaration: declaration.format == "otlp") (lib.concatMap (kind: lib.attrValues config.idr.telemetry.${kind}) ["logs" "metrics" "traces"]);
  grpcPort = lib.defaultTo 9095 (at ["server" "grpc_listen_port"] cfg.settings);
  # Ports of the listeners in Tempo's namespace; the internal server's gRPC
  # listener takes a random one.
  listeners =
    {
      "idr.tempo.port" = cfg.port;
      "idr.tempo.otlpPort" = cfg.otlpPort;
      "the internal server" = telemetryPort;
      "server.grpc_listen_port" = grpcPort;
    }
    // lib.optionalAttrs pushes {
      "idr.telemetry.otlp.grpcPort" = config.idr.telemetry.otlp.grpcPort;
      "idr.telemetry.otlp.httpPort" = config.idr.telemetry.otlp.httpPort;
    };
  sharedPorts = lib.filterAttrs (_: names: lib.length names > 1) (lib.groupBy (name: toString listeners.${name}) (lib.attrNames listeners));
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    top.self.modules.service.kafka-client
    (lib.modules.importApply ./alerts.nix {
      inherit unit;
      groups = ["idr-tempo"] ++ lib.optional (!replicated) "idr-tempo-scheduler";
    })
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.tempo = {
    package = mkOption {
      type = types.package;
      default =
        if replicated
        then
          pkgs.tempo.overrideAttrs (old: {
            patches = (old.patches or []) ++ [./live-store-start.patch ./block-builder-shutdown.patch];
          })
        else pkgs.tempo;
      defaultText = lib.literalMD "`pkgs.tempo`, with fixes for Kafka reader startup and block builder shutdown when running replicas";
      description = "Tempo package to run.";
    };
    port = mkOption {
      type = types.port;
      default = 3200;
      description = "TCP port of Tempo's HTTP API, which answers queries, on every address of its network namespace. Mesh peers reach it at `<mesh id>.mesh` when their entry lists the port in `inbound`.";
    };
    otlpPort = mkOption {
      type = types.port;
      default = 4317;
      description = "TCP port on which Tempo receives traces with OTLP over gRPC, on every address of its network namespace. Use this `port` for the collectors' sinks of kind `tempo`.";
    };
    gateway.id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      example = "10c100000011";
      description = ''
        Mesh ID of the gateway that takes the collectors' pushes in place of
        Tempo; null for none, when the collectors reach Tempo's API directly.
        The gateway is the sub-service `gateway`, an Envoy service, linked to
        Tempo's instance on its machine, and comes with the `module` of the
        sinks that name it. It takes only their pushes, each on the sink's
        port, to the sink's tenant, and Tempo takes no collectors other than
        through it. Envoy's settings are those of `services.gateway`.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "Tempo's Kafka-backed microservices on replicated mesh instances";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "WireGuard preshared key between Tempo replicas and between the replicas and their backend singleton.";
      };
      backendId = mkOption {
        type = types.strMatching "[0-9a-f]{12}";
        description = "Mesh ID of the elected sub-service that runs the backend scheduler and block-builder. Grant this ID access to Kafka and object storage as well as the replicas' ID.";
      };
      gossipPort = mkOption {
        type = types.ints.between 1 65532;
        default = 7946;
        description = "First of four consecutive TCP ports for Tempo's memberlist. The live-store and block-builder take the first port in their respective namespaces.";
      };
      kafka = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            id = mkOption {
              type = types.strMatching "[0-9a-f]{12}";
              description = "Mesh ID of the Kafka brokers, which the replicas and the backend each reach as their peer.";
            };
            psk = mkOption {
              type = top.idr-lib.types.secretSource;
              description = "Source of the mesh PSK shared by the brokers and both the replicas and the backend. The machines of all three read it.";
            };
            port = mkOption {
              type = types.port;
              default = 9092;
              description = "The brokers' port, their `idr.kafka.port`.";
            };
            module = mkOption {
              type = types.deferredModule;
              readOnly = true;
              description = "Module that the brokers' service imports: it declares the replicas and the backend as clients, with Tempo's topic and the grants that each needs.";
            };
          };
          config.module.imports = map (service: service.idr.kafkaClients.${cfg.replicas.kafka.id}.module) [config config.services.backend];
        });
        default = null;
        description = "The Kafka brokers that the replicas and the backend use, of the mesh, which become their peer, and the default of `settings.ingest.kafka.address`. Their module creates the topic and grants access to it. Without it, the settings name the brokers, which then need the topic and the grants by hand.";
      };
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      description = ''
        Tempo's configuration, in its own format. A secret reference, as
        `config.idr.secrets.<name>` gives, can take the place of any string,
        such as `storage.trace.s3.secret_key`: Tempo reads its content, without
        trailing newlines, on the machine. idr sets
        `server.http_listen_address`, `server.http_listen_port` and
        `distributor.receivers.otlp.protocols.grpc.endpoint` from its
        options, and the listener of `internal_server`. With replicas, idr
        also sets the targets and gRPC bind addresses. Lists concatenate,
        and a null setting is left out.
      '';
    };
    collectors = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          ports = mkOption {
            type = types.listOf types.port;
            default = [];
            apply = lib.unique;
            description = "Ports that the collector sends traces to directly, which must be `otlpPort`.";
          };
          buffers = mkOption {
            type = types.listOf types.ints.unsigned;
            default = [];
            description = "The `buffer` of the collector's sink on each of its machines, in seconds: how late a span may arrive and still be found by a search over its own time.";
          };
        };
      });
      default = {};
      internal = true;
      # Internal alone leaves the options of the entries in the reference.
      visible = false;
      description = "The collectors that send traces to Tempo, by their mesh ID, which the sink modules of the collectors' machines set.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Tempo service ${unit} needs a private network namespace. Set idr.network.join outside the mesh.";
        }
        {
          assertion = mesh.enable || (!cfg.replicas.enable && cfg.gateway.id == null);
          message = "idr.tempo.replicas.enable and idr.tempo.gateway.id of service ${unit} require the mesh. Set idr.mesh.id and enable the mesh.";
        }
        {
          assertion = ownedSet == [];
          message = "idr.tempo.settings of service ${unit} sets ${lib.concatMapStringsSep ", " (lib.concatStringsSep ".") ownedSet}: idr sets the listeners from idr.tempo.port and idr.tempo.otlpPort, and runs the internal server for the machine's collector.";
        }
        {
          assertion = wrongPorts == {};
          message = "idr.tempo of service ${unit} receives traces on otlpPort ${toString cfg.otlpPort}, but the sinks of collectors ${lib.concatStringsSep ", " (lib.mapAttrsToList (id: collector: "${id} send to port ${lib.concatMapStringsSep " and " toString collector.ports}") wrongPorts)}.";
        }
        {
          assertion = sharedPorts == {};
          message = "Listeners of service ${unit} share a port, so Tempo cannot start: ${lib.concatStringsSep "; " (lib.mapAttrsToList (port: names: "${lib.concatStringsSep " and " names} on ${port}") sharedPorts)}.";
        }
      ];

      idr.tempo.settings = {
        # Grafana searches and streams results on the one port.
        stream_over_http_enabled = mkDefault true;
        # Each sink sends its tenant.
        multitenancy_enabled = mkDefault true;
        server = {
          # Tempo's components reach each other on gRPC within the process.
          grpc_listen_address = lib.mkIf (!replicated) (mkDefault "127.0.0.1");
          # Metrics and profiles are on the internal server.
          register_instrumentation = mkDefault false;
        };
        storage.trace = {
          backend = mkDefault "local";
          local.path = mkDefault "${state}/blocks";
          wal.path = mkDefault "${state}/wal";
        };
        live_store = {
          wal.path = mkDefault "${state}/live-store/traces";
          wal.ingestion_time_range_slack = slack;
          shutdown_marker_dir = mkDefault "${state}/live-store/shutdown-marker";
        };
        # With replicas, the block-builder writes the blocks that last.
        block_builder = lib.mkIf replicated {wal.ingestion_time_range_slack = slack;};
        backend_scheduler.local_work_path = lib.mkIf (!replicated) (mkDefault "${state}/scheduler");
        # Stops sooner; the scheduler gives an unfinished job out again.
        backend_worker.finish_on_shutdown_timeout = mkDefault "5s";
        usage_report.reporting_enabled = mkDefault false;
        # A collector bounds a batch by its number of spans, not its size, and
        # drops a batch that the receiver refuses for its size, which is 4 MiB
        # upstream. 16 MiB is the limit of Tempo's own gRPC server. Keep it below
        # overrides.defaults.ingestion.burst_size_bytes: Tempo refuses a larger
        # request with a retry hint, and the collector then retries it forever.
        distributor.receivers.otlp.protocols.grpc.max_recv_msg_size_mib = mkDefault 16;
        # All machines write to one tenant, and after an outage they send what
        # they kept all at once. Tempo drops traces beyond the limit after it
        # has acknowledged them.
        overrides.defaults.ingestion.max_traces_per_user = mkDefault 0;
      };

      # What the command idr-tempo reads.
      configData."admin.json".text = builtins.toJSON ({
          version = 1;
          api = "http://127.0.0.1:${toString cfg.port}${lib.defaultTo "" (at ["http_api_prefix"] cfg.settings)}/api/traces";
          otlp = "127.0.0.1:${toString cfg.otlpPort}";
        }
        # Tempo then takes each request for this tenant, whichever it names.
        // lib.optionalAttrs (!lib.any (option: at [option] cfg.settings == true) ["multitenancy_enabled" "auth_enabled"]) {tenant = "single-tenant";}
        // (
          if replicated
          then {
            scheduler = "${cfg.replicas.backendId}.mesh:${toString grpcPort}";
            meshId = mesh.id;
            inherit grpcPort;
          }
          else lib.optionalAttrs (lib.elem (at ["target"] cfg.settings) [null "all"]) {scheduler = "127.0.0.1:${toString grpcPort}";}
        ));
    }
    (lib.mkIf (!replicated) {
      idr.secrets-used = single.secrets;
      # Tempo reads its settings when it starts, so a changed secret restarts it.
      idr.secrets-restarts = single.restartTargets;

      configData."settings.json".source = single.verified;

      process.argv = single.argv;

      systemd.service = {
        description = "Grafana Tempo traces store ${unit}";
        serviceConfig =
          single.serviceConfig
          // {
            # Started once Tempo answers; failed once it has gone. The wait has no
            # time limit, which would stop a long replay of the write-ahead log
            # and start it over.
            ExecStartPost = top.idr-lib.waitForHttp pkgs "Tempo" "http://127.0.0.1:${toString cfg.port}/ready";
            TimeoutStartSec = "infinity";
          };
      };

      idr.mesh = lib.mkIf mesh.enable {
        healthChecks.ready.http = {
          inherit (cfg) port;
          path = "/ready";
        };
      };

      idr.telemetry = {
        metrics.tempo = {
          format = "prometheus";
          tcp.port = telemetryPort;
        };
        profiles.tempo.tcp.port = telemetryPort;
      };
    })
    (lib.mkIf replicated (lib.mkMerge [
      replicas.service
      {
        inherit (replicas) assertions;
        idr.tempo.settings = replicas.defaults;
        idr.network.restartOnAddressChange = lib.mkDefault true;
        idr.mesh = replicas.meshConfig;
        idr.secrets-used = [cfg.replicas.psk];
        services.backend = replicas.backend;
        idr.kafkaClients = replicas.kafkaClients;
      }
    ]))
  ];
}
