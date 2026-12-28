# Grafana Loki, the store of the logs that collectors send,
# configured in its own format, with secrets that reach it as systemd
# credentials, never through the store.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.loki;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  loki = lib.getExe' cfg.package "loki";

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData.rules.path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,26}" unit != null
    then "loki-${unit}"
    else "loki-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  configFile = "/run/${instance}/config.json";
  # Loki's internal server: readiness, metrics and profiles, without its API.
  telemetryPort = 3101;

  belowSettings = loc:
    if loc == []
    then []
    else if lib.take 3 loc == ["idr" "loki" "settings"]
    then lib.drop 3 loc
    else belowSettings (lib.tail loc);
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Loki configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc:
        if belowSettings loc == ["schema_config" "configs"]
        then "from"
        else null;
    })
    json
    ;

  setting = path: lib.attrByPath path null cfg.settings;
  settingOr = path: fallback: lib.defaultTo fallback (setting path);
  defined = path: setting path != null;
  ownedPaths = [["server" "http_listen_address"] ["server" "http_listen_port"] ["internal_server"]];
  owned = lib.filter defined ownedPaths;
  provided = {
    # No address: Loki listens on every address of the namespace, the mesh's
    # for peers and loopback for the health checks.
    server.http_listen_port = cfg.port;
    internal_server = {
      enable = true;
      http_listen_address = "127.0.0.1";
      http_listen_port = telemetryPort;
      # It also listens for gRPC, on a random port.
      grpc_listen_address = "127.0.0.1";
      register_instrumentation = true;
    };
  };
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = lib.recursiveUpdate cfg.settings (provided // lib.optionalAttrs (cfg.settings ? schema_config.configs) {schema_config.configs = schemas;});
  };
  # Loki's own check of its settings, with a placeholder for each secret.
  verified = pkgs.runCommand "${instance}-verified" {} ''
    ${loki} -verify-config -config.file=${rendered.placeholders} > "$out" 2>&1 || { cat "$out"; exit 1; }
  '';

  mesh = config.idr.mesh;
  replicas = mesh.enable && cfg.replicas.enable;
  target = settingOr ["target"] "all";
  joinMembers = settingOr ["memberlist" "join_members"] [];
  # Manual clusters also bypass the single-instance defaults.
  single = !replicas && target == "all" && joinMembers == [];
  replicationFactor = settingOr ["ingester" "lifecycler" "ring" "replication_factor"] (settingOr ["common" "replication_factor"] 1);
  grpcPort = settingOr ["server" "grpc_listen_port"] 9095;
  grpcAddress = settingOr ["server" "grpc_listen_address"] "::";
  localGrpcAddress =
    if grpcAddress == ""
    then "::1"
    else lib.defaultTo grpcAddress (top.idr-lib.listenerAddress grpcAddress);
  localGrpcEndpoint = "${top.idr-lib.normalizeHost localGrpcAddress}:${toString grpcPort}";
  localFrontend =
    settingOr ["frontend" "scheduler_address"] ""
    == ""
    && settingOr ["frontend" "downstream_url"] "" == ""
    && setting ["query_scheduler" "use_scheduler_ring"] != true;
  gossipPort = settingOr ["memberlist" "bind_port"] 7946;
  meshSeed = "dns+${mesh.id}.mesh:${toString gossipPort}";
  rejoinInterval = settingOr ["memberlist" "rejoin_interval"] "";
  usesThanos = settings: (settings.storage_config.use_thanos_objstore or false) == true;
  rulerStorage = settings:
    if usesThanos settings
    then {
      type = ["ruler_storage" "backend"];
      directory = ["ruler_storage" "local" "directory"];
    }
    else {
      type = ["ruler" "storage" "type"];
      directory = ["ruler" "storage" "local" "directory"];
    };
  rulerBackend = setting (rulerStorage cfg.settings).type;
  writableLocalRules =
    rulerBackend
    == "filesystem"
    || (usesThanos cfg.settings && rulerBackend == null && settingOr ["ruler_storage" "filesystem" "dir"] "" != "");
  localStores =
    ["filesystem"]
    ++ lib.attrNames (settingOr ["storage_config" "named_stores" "filesystem"] {})
    ++ lib.attrNames (settingOr ["storage_config" "object_store" "named_stores" "filesystem"] {});
  rings = [
    ["common" "ring"]
    ["ingester" "lifecycler" "ring"]
    ["distributor" "ring"]
    ["compactor" "compactor_ring"]
    ["ruler" "ring"]
    ["query_scheduler" "scheduler_ring"]
  ];
  offMesh = address:
    lib.isString address
    && (top.idr-lib.isIPv4 address || lib.hasPrefix "::ffff:" (lib.toLower address) || lib.elem address ["::1" "localhost"]);
  # Memberlist otherwise chooses the first IPv6 interface. A mesh instance name
  # gives rings distinct IDs when replicas share a hostname.
  meshAddressFlags =
    lib.optional (!defined ["memberlist" "advertise_addr"]) "-memberlist.advertise-addr"
    ++ lib.optional (!defined ["common" "ring" "instance_id"]) "-common.storage.ring.instance-id"
    ++ lib.optional (!defined ["frontend_worker" "id"]) "-querier.id";
  startReplica = pkgs.writers.writeNu "loki-replica" ''
    def main [loki: path, config: path] {
      let address = (${lib.getExe' pkgs.iproute2 "ip"} -j -6 address show dev idr-mesh scope global
        | from json
        | get 0.addr_info
        | where prefixlen == 128
        | get local
        | first)
      let identity = open /run/idr-mesh/host/instance.json
      if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
      let flags = (${builtins.toJSON meshAddressFlags} | each {|name|
        let value = if ($name | str ends-with "advertise-addr") { $address } else { $identity.state }
        $"($name)=($value)"
      })
      exec $loki $"-config.file=($config)" ...$flags
    }
  '';
  # Loki takes schema periods only in the order of their dates, and merged
  # definitions keep the order of the modules that give them.
  schemas = let
    configs = cfg.settings.schema_config.configs or [];
  in
    if lib.isList configs && lib.all (period: lib.isString (period.from or null)) configs
    then lib.sort (a: b: a.from < b.from) configs
    else configs;
  collectors = lib.attrValues cfg.collectors;
  # A collector that was cut off sends what it kept, up to its buffer, when it
  # reaches Loki again; the margin covers the time that this takes.
  oldest = lib.foldl' lib.max 0 (lib.concatMap (collector: collector.buffers) collectors) + 30 * 60;
  identity = ["machine" "source" "service.name"];
  indexed = identity ++ lib.subtractLists identity (lib.unique (lib.sort lib.lessThan (lib.concatMap (collector: collector.labels) collectors)));
  misdirected = lib.attrNames (lib.filterAttrs (_: collector: lib.any (port: port != cfg.port) collector.ports) cfg.collectors);
  # Ports of the listeners in Loki's namespace.
  listeners =
    {
      "idr.loki.port" = cfg.port;
      "the internal server" = telemetryPort;
      "server.grpc_listen_port" = grpcPort;
    }
    // lib.optionalAttrs replicas {"memberlist.bind_port" = gossipPort;};
  sharedPorts = lib.filterAttrs (_: names: lib.length names > 1) (lib.groupBy (name: toString listeners.${name}) (lib.attrNames listeners));
  alertmanagerUrl = setting ["ruler" "alertmanager_url"];
  discoverAlertmanagers = lib.isString alertmanagerUrl && lib.any (lib.hasPrefix "dns+") (lib.splitString "," alertmanagerUrl);
  # Groups with a rule of the kind, alert or record, by tenant, namespace and
  # name.
  groupsWith = kind:
    lib.concatLists (lib.mapAttrsToList (tenant: namespaces:
      lib.concatLists (lib.mapAttrsToList (namespace: groups:
        lib.mapAttrsToList (name: _: "${tenant}.${namespace}.${name}")
        (lib.filterAttrs (_: group: lib.any (rule: rule ? ${kind}) (group.rules or [])) groups))
      namespaces))
    cfg.rules);
  alerting = groupsWith "alert";
  recording = groupsWith "record";
  # Without it, Loki discards the results of every recording rule.
  remoteWrite = (cfg.settings.ruler.remote_write.enabled or false) == true;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ruler.nix {
      inherit top;
      storage = rulerStorage;
    })
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.loki = {
    package = mkOption {
      type = types.package;
      default =
        if discoverAlertmanagers
        then pkgs.callPackage ./package.nix {}
        else pkgs.grafana-loki;
      defaultText = lib.literalMD ''
        `pkgs.grafana-loki`, with IDR's DNS discovery patch when
        `ruler.alertmanager_url` uses `dns+`
      '';
      description = "Grafana Loki package to run.";
    };
    port = mkOption {
      type = types.port;
      default = 3100;
      description = ''
        TCP port of Loki's HTTP API, on every address of its network namespace.
        The port serves Loki's whole API, without authentication: pushes,
        queries of every tenant and the administrative endpoints. Peers reach
        it at `<mesh id>.mesh` when their entry lists the port in `inbound`,
        as the sink modules of collectors do without `gateway`.
      '';
    };
    gateway.id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      example = "10c100000011";
      description = ''
        Mesh ID of the gateway that takes the collectors' pushes in place of
        Loki; null for none, when the collectors reach Loki's API directly.
        The gateway is the sub-service `gateway`, an Envoy service, linked to
        Loki's instance on its machine, and comes with the `module` of the
        sinks that name it. It takes only their pushes, each on the sink's
        port, to the sink's tenant, and Loki takes no collectors other than
        through it. Envoy's settings are those of `services.gateway`.
      '';
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      description = ''
        Loki's configuration, in its own format. A secret reference or source
        can take the place of any string: Loki reads its value, without
        trailing newlines, when it starts. Entries of `schema_config.configs`
        merge by `from`, and Loki gets them sorted by it. A null setting is
        left out. idr sets
        `server.http_listen_port` from `port` and runs Loki's internal server
        for the machine's collector, so the settings take neither them nor
        `server.http_listen_address`.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "memberlist peering and rolling restarts of Loki replicas";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "WireGuard preshared key shared by the replicas of this Loki service.";
      };
    };
    collectors = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          ports = mkOption {
            type = types.listOf types.port;
            default = [];
            apply = lib.unique;
            description = "The ports that the collectors send to directly, which must be `idr.loki.port`.";
          };
          buffers = mkOption {
            type = types.listOf types.ints.unsigned;
            default = [];
            description = "For each machine, how old in seconds the logs can be that its collector sends after an outage. Loki accepts lines of the largest.";
          };
          labels = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "Resource attributes that the collectors put on OTLP logs, which Loki keeps as stream labels.";
          };
        };
      });
      default = {};
      internal = true;
      # Internal alone leaves the options of the entries in the reference.
      visible = false;
      description = "What the collectors that send logs to this Loki declare, by their mesh service ID. The sink module of each machine that runs the collector sets its part.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Loki service ${unit} serves an unauthenticated API. Set idr.mesh.id on a mesh machine or use idr.network.join to run it in a private network namespace.";
      }
      {
        assertion = mesh.enable || (!cfg.replicas.enable && cfg.gateway.id == null && cfg.alertmanager == null);
        message = "The replicas, gateway and Alertmanager options of idr.loki on ${unit} require the mesh. Outside the mesh, configure Loki directly in idr.loki.settings.";
      }
      {
        assertion = lib.isList schemas && schemas != [];
        message = ''
          idr.loki.settings.schema_config.configs of service ${unit} is empty: give Loki's schema periods, such as
            [{from = "2026-12-01"; store = "tsdb"; object_store = "filesystem"; schema = "v13"; index = {prefix = "index_"; period = "24h";};}]
          with a from date before the first logs.'';
      }
      {
        assertion = owned == [];
        message = "idr.loki.settings of service ${unit} sets ${lib.concatMapStringsSep ", " (lib.concatStringsSep ".") owned}: idr sets the port from idr.loki.port, listens on every address of the namespace, and runs the internal server for the machine's collector.";
      }
      {
        assertion = misdirected == [];
        message = "idr.loki.collectors of service ${unit}: the collectors ${lib.concatStringsSep ", " misdirected} send to another port than idr.loki.port, ${toString cfg.port}.";
      }
      {
        assertion = sharedPorts == {};
        message = "Listeners of service ${unit} share a port, so Loki cannot start: ${lib.concatStringsSep "; " (lib.mapAttrsToList (port: names: "${lib.concatStringsSep " and " names} on ${port}") sharedPorts)}.";
      }
      {
        assertion = !mesh.enable || lib.elem (settingOr ["server" "http_listen_network"] "tcp") ["" "tcp" "tcp6"];
        message = "Loki's HTTP listener needs IPv6 to serve peers of ${unit}.";
      }
      {
        assertion = !replicas || target == "all";
        message = "idr.loki.replicas of service ${unit} needs target = all.";
      }
      {
        assertion =
          !replicas
          || (
            lib.isList schemas
            && lib.all (period: !lib.elem (period.object_store or "filesystem") localStores) schemas
            && (!(settingOr ["compactor" "retention_enabled"] true) || !lib.elem (setting ["compactor" "delete_request_store"]) localStores)
            && !writableLocalRules
          );
        message = "idr.loki.replicas of service ${unit} needs object storage for every schema period, the compactor's deletion requests, and any writable rule store.";
      }
      {
        assertion =
          !replicas
          || (
            joinMembers
            != []
            && lib.isString rejoinInterval
            && !lib.hasPrefix "-" rejoinInterval
            && builtins.match ".*[1-9].*" rejoinInterval != null
            && (joinMembers != [meshSeed] || (setting ["memberlist" "abort_if_join_fails"] != true && setting ["memberlist" "abort_if_fast_join_fails"] != true))
            && lib.all (ring: setting (ring ++ ["kvstore" "store"]) != "inmemory") rings
            && replicationFactor >= 3
          );
        message = "idr.loki.replicas of service ${unit} needs membership with periodic rejoin, shared rings, and a replication factor of at least three. When mesh DNS is the only seed it must allow startup without a seed.";
      }
      {
        assertion =
          !replicas
          || (
            grpcPort
            != 0
            && gossipPort != 0
            # Memberlist advertises its default port, not the one it binds.
            && settingOr ["memberlist" "advertise_port"] 7946 == gossipPort
            && lib.elem (settingOr ["server" "grpc_listen_network"] "tcp") ["" "tcp" "tcp6"]
            && lib.any (address: !offMesh address) (settingOr ["memberlist" "bind_addr"] [])
            && !lib.any (path: offMesh (setting path)) [
              ["server" "grpc_listen_address"]
              ["memberlist" "advertise_addr"]
              ["common" "instance_addr"]
              ["common" "ring" "instance_addr"]
            ]
          );
        message = "idr.loki.replicas of service ${unit} needs gossip and gRPC on fixed ports reachable by its peers, and memberlist.advertise_port equal to memberlist.bind_port.";
      }
      {
        assertion = alertmanagerUrl != null && alertmanagerUrl != "" || alerting == [];
        message = "idr.loki.rules of service ${unit} has alerting rules, in the groups ${lib.concatStringsSep ", " alerting}, but Loki sends alerts to no Alertmanager: set idr.loki.alertmanager, or ruler.alertmanager_url in idr.loki.settings.";
      }
      {
        assertion = !discoverAlertmanagers || cfg.package != pkgs.grafana-loki;
        message = "idr.loki.alertmanager of service ${unit} needs a Loki package with AAAA discovery, such as the default with the IDR patch.";
      }
      {
        assertion = remoteWrite || recording == [];
        message = "idr.loki.rules of service ${unit} has recording rules, in the groups ${lib.concatStringsSep ", " recording}, but Loki writes their results nowhere: enable ruler.remote_write in idr.loki.settings, with a client that writes to a Prometheus remote-write endpoint, such as Mimir's /api/v1/push.";
      }
    ];

    idr.loki.settings = let
      ifSingle = lib.mkIf single;
    in
      lib.mkMerge [
        {
          common = {
            path_prefix = lib.mkDefault state;
            # Loki looks for an address of its own on private IPv4 interfaces,
            # which a mesh namespace lacks, and does not start without one.
            instance_addr = ifSingle (lib.mkDefault "127.0.0.1");
            replication_factor = ifSingle (lib.mkDefault 1);
            ring.kvstore.store = ifSingle (lib.mkDefault "inmemory");
          };
          server.grpc_listen_address = ifSingle (lib.mkDefault "127.0.0.1");
          # Loki waits this long, 15 seconds by default, before it reports that it
          # is ready, so that other instances see it in the ring. A single
          # instance has none.
          ingester.lifecycler.min_ready_duration = ifSingle (lib.mkDefault "0s");
          # Used only by schema periods whose object_store is filesystem.
          storage_config.filesystem.directory = lib.mkDefault "${state}/chunks";
          # Read-only rules that the deployment gives; a changed directory is
          # read at the next poll, without a restart.
          ruler = {
            storage = {
              type = lib.mkDefault "local";
              local.directory = lib.mkDefault config.configData.rules.path;
            };
            poll_interval = lib.mkDefault "1m";
            wal.dir = lib.mkDefault "${state}/ruler-wal";
          };
          compactor = {
            # Makes limits_config.retention_period apply.
            retention_enabled = lib.mkDefault true;
            delete_request_store = lib.mkDefault (
              if schemas == []
              then "filesystem"
              else (lib.last schemas).object_store or "filesystem"
            );
          };
          limits_config = {
            # With retention_enabled, Loki would otherwise serve its deletion API
            # to every peer of its port. Retention applies either way.
            deletion_mode = lib.mkDefault "disabled";
            # Only the labels that the collectors set become stream labels; every
            # other resource attribute is structured metadata, so that a sender
            # cannot open streams. An entry of the settings adds to this one.
            otlp_config.resource_attributes = {
              ignore_defaults = lib.mkDefault true;
              attributes_config = [
                {
                  action = "index_label";
                  attributes = indexed;
                }
              ];
            };
            reject_old_samples_max_age = lib.mkIf (oldest > 7 * 24 * 3600) (lib.mkDefault "${toString oldest}s");
          };
          analytics.reporting_enabled = lib.mkDefault false;
        }
        (lib.mkIf replicas {
          common = {
            instance_interface_names = lib.mkDefault ["idr-mesh"];
            replication_factor = lib.mkDefault 3;
            # Loki applies the common ring to the ingester, distributor,
            # compactor, ruler and query scheduler unless they override it.
            ring = {
              kvstore.store = lib.mkDefault "memberlist";
              instance_enable_ipv6 = lib.mkDefault true;
            };
          };
          memberlist = {
            bind_addr = lib.mkDefault ["::"];
            join_members = lib.mkDefault [meshSeed];
            # Rejoin only starts after the initial retries. DNS has no
            # seed addresses when all replicas start unready.
            max_join_retries = lib.mkDefault 1;
            rejoin_interval = lib.mkDefault "5s";
          };
          # A frontend must keep its worker while mesh DNS withdraws it for
          # a drain. Its querier still reads from the cluster's ingesters.
          frontend_worker.frontend_address = lib.mkIf localFrontend (lib.mkDefault localGrpcEndpoint);
          frontend.instance_enable_ipv6 = lib.mkDefault true;
          ruler.enable_sharding = lib.mkDefault true;
          ingester = {
            # An expired peer must not keep its replacement out of mesh DNS.
            lifecycler.readiness_check_ring_health = lib.mkDefault false;
            # A replacement with a fresh mesh instance name leaves the old
            # ingester counting against the quorum until the ring forgets it.
            autoforget_unhealthy = lib.mkDefault true;
            wal.flush_on_shutdown = lib.mkDefault true;
          };
          # The next compactor needs pending deletions even if the former
          # leader's disk is gone.
          compactor.deletion_marker_object_store_prefix = lib.mkDefault "retention-markers/";
        })
      ];

    # What the command idr-loki reads.
    configData."admin.json".text = builtins.toJSON ({
        version = 1;
        path = "${settingOr ["server" "http_path_prefix"] ""}/loki/api/v1/delete";
      }
      # Loki then takes each request for this tenant, whichever it names.
      // lib.optionalAttrs (settingOr ["auth_enabled"] true != true) {tenant = "fake";}
      // lib.optionalAttrs replicas {
        meshId = mesh.id;
        inherit grpcPort replicationFactor;
      }
      // lib.optionalAttrs single {address = localGrpcEndpoint;});

    idr.secrets-used = rendered.secrets ++ lib.optional replicas cfg.replicas.psk;
    # Loki reads its settings when it starts, so a changed secret restarts it.
    idr.secrets-restarts = rendered.restartTargets;

    process.argv =
      if replicas && meshAddressFlags != []
      then [startReplica loki configFile]
      else [loki "-config.file=${configFile}"];

    systemd.service = {
      description = "Grafana Loki log store ${unit}";
      # Building the unit verifies the settings. A build for another platform
      # cannot run Loki.
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      serviceConfig = {
        # Started once its settings are written.
        Type = "exec";
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
        RuntimeDirectory = instance;
        # The written settings hold the secrets.
        LoadCredential = rendered.credentials;
        ExecStartPre = rendered.render configFile;
        # Started once Loki is ready, which it is after it has replayed its
        # write-ahead log; failed once it has gone. A time limit would kill a
        # long replay and start it over.
        ExecStartPost = top.idr-lib.waitForHttp pkgs "Loki" "http://127.0.0.1:${toString telemetryPort}/ready";
        TimeoutStartSec = "infinity";
        TimeoutStopSec = lib.mkIf replicas (lib.mkDefault "15min");
        Restart = "always";
        RestartSec = "5s";
        # With deletion off, Loki logs an error and a warning for each part
        # of a query, which asks for the generation of the results cache.
        LogFilterPatterns = "~deletion is not available for this tenant";
        # Loki lists the namespace's interfaces, and logs a warning for each
        # of its components that cannot. A replica finds its mesh address there.
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };

    # The mesh registers the instance while it is ready.
    idr.mesh.healthChecks = lib.mkIf mesh.enable {
      ready.http = {
        host = "127.0.0.1";
        port = telemetryPort;
        path = "/ready";
      };
    };
    idr.network.restartOnAddressChange = lib.mkDefault replicas;
    idr.mesh.instanceName = lib.mkIf replicas (lib.mkDefault {generate = true;});
    idr.mesh.rolling.enable = lib.mkIf replicas (lib.mkDefault true);
    idr.mesh.peers = lib.mkIf replicas {
      ${mesh.id} = {
        inherit (cfg.replicas) psk;
        inbound = {
          gossip = {
            proto = "tcp";
            port = gossipPort;
          };
          grpc = {
            proto = "tcp";
            port = grpcPort;
          };
        };
      };
    };

    idr.telemetry = {
      metrics.loki = {
        format = "prometheus";
        tcp.port = telemetryPort;
      };
      profiles.loki.tcp.port = telemetryPort;
      # The service can run under any name, which the dashboard's queries
      # take from the variable source.
      dashboards.loki = {
        file = ./dashboards/loki.json;
        folder = lib.mkDefault "Loki";
        sourceVariable = "source";
        inputs = {
          metrics.signal = "metrics";
          logs = {
            signal = "logs";
            optional = true;
          };
          # The gateway is a sub-service, a source of its own.
          gateway = {
            signal = "metrics";
            source = lib.mkIf (cfg.gateway.id != null) "${unit}-gateway";
            optional = true;
          };
        };
      };
    };
  };
}
