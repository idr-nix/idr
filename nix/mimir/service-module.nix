top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  cfg = config.idr.mimir;
  mesh = config.idr.mesh;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  mimir = lib.getExe' cfg.package "mimir";

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData.rules.path));
  # The dynamic user and its directories, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,25}" unit != null
    then "mimir-${unit}"
    else "mimir-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  configFile = "/run/${instance}/config.json";

  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Mimir configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      # Mimir's lists have no field that identifies their elements.
      key = _: null;
    })
    json
    ;

  setting = path: lib.attrByPath path null cfg.settings;
  settingOr = path: fallback: lib.defaultTo fallback (setting path);
  defined = path: setting path != null;
  # Settings that idr owns: peers reach the API on every address, at
  # idr.mimir.port.
  owned = [["server" "http_listen_address"] ["server" "http_listen_port"]];
  grpcPort = settingOr ["server" "grpc_listen_port"] 9095;
  grpcAddress = settingOr ["server" "grpc_listen_address"] "";
  grpcNetwork = settingOr ["server" "grpc_listen_network"] "tcp";
  gossipPort = settingOr ["memberlist" "bind_port"] 7946;
  # Mimir's automatic local scheduler address is IPv4 loopback.
  localScheduler = let
    wildcard = lib.elem grpcAddress ["" "::" "0.0.0.0"];
    address =
      if wildcard
      then "::1"
      else grpcAddress;
  in
    if setting ["query_scheduler" "service_discovery_mode"] == "ring" || (wildcard && grpcNetwork != "tcp6")
    then null
    else "${top.idr-lib.normalizeHost address}:${toString grpcPort}";
  provided.server = {
    http_listen_address = "::";
    http_listen_port = cfg.port;
  };
  # Defaults derived from the merged settings are applied when rendering.
  replicaDefaults =
    {memberlist.advertise_port = gossipPort;}
    // lib.optionalAttrs (localScheduler != null) {
      frontend.scheduler_address = localScheduler;
      frontend_worker.scheduler_address = localScheduler;
    };
  settings = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = lib.recursiveUpdate (lib.recursiveUpdate (lib.optionalAttrs cfg.replicas.enable replicaDefaults) cfg.settings) provided;
  };

  buffers = lib.concatMap (collector: collector.buffers) (lib.attrValues cfg.collectors);
  # A collector sends samples up to its buffer old after an outage, and its
  # replay takes time on top.
  outOfOrderWindow = lib.foldl' lib.max 0 buffers + 30 * 60;
  wrongPorts = lib.filterAttrs (_: collector: lib.any (port: port != cfg.port) collector.ports) cfg.collectors;

  rings = {
    "ingester.ring" = ["ingester" "ring"];
    "distributor.ring" = ["distributor" "ring"];
    "compactor.ring" = ["compactor" "sharding_ring"];
    "store-gateway.sharding-ring" = ["store_gateway" "sharding_ring"];
    "query-scheduler.ring" = ["query_scheduler" "ring"];
    "querier.ring" = ["querier" "ring"];
    "ruler.ring" = ["ruler" "ring"];
  };
  # The gossip transport picks an address from any interface and the rings
  # default to the hostname, which colocated replicas share.
  meshAddressFlags =
    lib.optional (!defined ["memberlist" "advertise_addr"]) "memberlist.advertise-addr"
    ++ lib.optional (!defined ["frontend_worker" "id"]) "querier.id"
    ++ lib.mapAttrsToList (flag: _: "${flag}.instance-id")
    (lib.filterAttrs (_: path: !defined (path ++ ["instance_id"])) rings);
  startReplica = pkgs.writers.writeNu "mimir-replica" ''
    def main [mimir: path, config: path] {
      let addresses = (${lib.getExe' pkgs.iproute2 "ip"} -j -6 address show dev idr-mesh scope global
        | from json
        | get 0.addr_info
        | where {|entry| $entry.prefixlen? == 128}
        | get local)
      if ($addresses | length) != 1 {
        error make {msg: "Mimir needs its assigned IPv6 address on idr-mesh"}
      }
      let address = $addresses | first
      let identity = open /run/idr-mesh/host/instance.json
      if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
      let flags = (${builtins.toJSON meshAddressFlags} | each {|flag|
        let value = if ($flag | str ends-with "advertise-addr") { $address } else { $identity.state }
        $"-($flag)=($value)"
      })
      exec $mimir $"-config.file=($config)" ...$flags
    }
  '';
  meshAddress = {
    instance_interface_names = mkDefault ["idr-mesh"];
    instance_enable_ipv6 = mkDefault true;
  };
  ring =
    if cfg.replicas.enable
    then meshAddress // {kvstore.store = mkDefault "memberlist";}
    else {
      instance_addr = mkDefault "::1";
      kvstore.store = mkDefault "inmemory";
    };
  replicationFactor =
    if cfg.replicas.enable
    then 3
    else 1;
  backend = component:
    settingOr [component "backend"] (settingOr ["common" "storage" "backend"] "filesystem");
  replicaS3Assertion = component: {
    assertion =
      backend component
      != "s3"
      || lib.all
      (field: !lib.elem (settingOr [component "s3" field] (setting ["common" "storage" "s3" field])) [null ""])
      ["endpoint" "bucket_name"];
    message = "idr.mimir.settings.${component} of service ${unit} needs an S3 endpoint and bucket_name, which can also come from common.storage.s3.";
  };
  loopback = address: lib.elem address ["::1" "localhost"] || (lib.isString address && lib.hasPrefix "127." address);
  replicaRingAssertions = path: let
    prefix = "idr.mimir.settings.${lib.concatStringsSep "." path} of service ${unit}";
    address = setting (path ++ ["instance_addr"]);
    port = setting (path ++ ["instance_port"]);
  in [
    {
      assertion = setting (path ++ ["kvstore" "store"]) != "inmemory";
      message = "${prefix} needs a shared kvstore with replicas enabled.";
    }
    {
      assertion =
        !loopback address
        && !lib.elem address ["::" "0.0.0.0"]
        && (!lib.elem address [null ""] || setting (path ++ ["instance_enable_ipv6"]) == true);
      message = "${prefix} needs a reachable instance_addr or instance_enable_ipv6 for mesh address discovery.";
    }
    {
      assertion = lib.elem port [null 0 grpcPort];
      message = "${prefix} must advertise server.grpc_listen_port with replicas enabled.";
    }
  ];

  # Building the service runs Mimir's own check of its configuration, with
  # placeholders for the secrets.
  checked = pkgs.runCommand "${instance}-config-checked" {} ''
    ${mimir} -config.file=${settings.placeholders} -modules ${lib.escapeShellArgs (lib.optionals cfg.replicas.enable (map (flag: "-${flag}=fd00::1") meshAddressFlags))} > /dev/null
    touch "$out"
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.mesh
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ruler.nix {
      inherit top;
      app = "mimir";
      name = "Mimir";
      language = "PromQL";
      lint = {
        program = "mimirtool";
        # Mimir's ruler parses experimental functions too. `rules check`
        # would also refuse recording rules without a colon in their names,
        # which the ruler takes.
        arguments = ["rules" "lint" "--dry-run" "--enable-experimental-functions"];
      };
      urlSetting = ["limits" "ruler_alertmanager_client_config" "alertmanager_url"];
      alertmanagerUrlPrefix = "dns+http://";
      storage = _: {
        type = ["ruler_storage" "backend"];
        directory = ["ruler_storage" "local" "directory"];
      };
      example = ''
        {
          anonymous.operations.disks.rules = [
            {
              alert = "DiskAlmostFull";
              expr = "node_filesystem_avail_bytes / node_filesystem_size_bytes < 0.05";
              for = "15m";
              labels.severity = "page";
            }
          ];
        }
      '';
    })
    # Where an operator's idr.dataDir goes, with idr's systemd module.
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectory) {idr.stateDirectory = "/var/lib/private/${instance}";};})
    (lib.modules.importApply ../grafana/query-gateway.nix {
      inherit top;
      kind = "mimir";
    })
    (lib.modules.importApply ../alloy/gateway.nix {
      inherit top;
      kind = "mimir";
      # Prometheus remote write, which the collectors use for all metrics.
      paths = ["/api/v1/push"];
      port = mimir: mimir.port;
    })
  ];

  options.idr.mimir = {
    package = mkOption {
      type = types.package;
      default = pkgs.mimir;
      defaultText = lib.literalExpression "pkgs.mimir";
      description = "Mimir package to run, by default the one of idr's nixpkgs.";
    };
    port = mkOption {
      type = types.port;
      default = 8080;
      description = ''
        TCP port of Mimir's HTTP API, on every address of its mesh namespace:
        it takes samples, answers queries and administrative requests, and
        serves Mimir's own metrics. Peers reach it at `<mesh id>.mesh` when
        their entry lists the port in `inbound`, as the sink modules of
        collectors do without `gateway`.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "monolithic Mimir replicas that share object storage and peer over the mesh";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "Mesh PSK that all replicas of this Mimir service share.";
      };
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      description = ''
        Mimir's configuration, in its own format. A secret reference, as
        `config.idr.secrets.<name>` gives, or a SOPS source can take the place
        of any string, such as `blocks_storage.s3.secret_access_key`: Mimir
        reads it on the machine, without trailing newlines, and restarts when
        it changes. Lists concatenate. A null setting is left out, also one
        that idr sets by default.
      '';
    };
    collectors = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          ports = mkOption {
            type = types.listOf types.port;
            default = [];
            apply = lib.unique;
            description = "The ports that the collectors send to directly, which must be `idr.mimir.port`.";
          };
          buffers = mkOption {
            type = types.listOf types.ints.unsigned;
            default = [];
            description = "For each machine of the collectors, how old in seconds the samples may be that it still sends after an outage.";
          };
        };
      });
      default = {};
      internal = true;
      # Its sub-options too.
      visible = false;
      description = ''
        The collectors that send to this instance, by their mesh ID, as the
        sink modules of their machines declare them. The largest buffer, plus
        30 minutes, is the default of `limits.out_of_order_time_window`.
      '';
    };
  };

  config = {
    assertions =
      map (path: {
        assertion = !(defined path);
        message = "idr.mimir.settings.${lib.concatStringsSep "." path} of service ${unit}: idr sets it from idr.mimir.port.";
      })
      owned
      ++ [
        {
          assertion = !(defined ["server" "http_path_prefix"]);
          message = "idr.mimir.settings.server.http_path_prefix of service ${unit}: the readiness check, the declaration of Mimir's metrics and the collectors use Mimir's paths without a prefix.";
        }
        {
          assertion = cfg.port != grpcPort;
          message = "idr.mimir.port of service ${unit}, ${toString cfg.port}, is also Mimir's gRPC port, server.grpc_listen_port. Give one of them another port.";
        }
        {
          assertion = wrongPorts == {};
          message = "idr.mimir.collectors of service ${unit}: ${lib.concatStringsSep ", " (lib.mapAttrsToList (id: collector: "the collectors ${id} send to port ${lib.concatMapStringsSep " and " toString collector.ports}") wrongPorts)}, but Mimir listens on idr.mimir.port ${toString cfg.port}. Give their sinks that port.";
        }
      ]
      ++ lib.optionals cfg.replicas.enable ([
          {
            assertion = lib.elem "all" (lib.splitString "," (settingOr ["target"] "all"));
            message = "idr.mimir.settings.target of service ${unit} must include all with replicas enabled.";
          }
          {
            assertion = !lib.elem (backend "blocks_storage") ["" "filesystem" "local"];
            message = "idr.mimir.settings.blocks_storage of service ${unit} must use object storage with replicas enabled.";
          }
          {
            assertion = backend "ruler_storage" != "filesystem";
            message = "idr.mimir.settings.ruler_storage of service ${unit} must use local rule files or object storage with replicas enabled.";
          }
          {
            assertion = settingOr ["ingester" "ring" "replication_factor"] 3 >= 2;
            message = "idr.mimir.settings.ingester.ring.replication_factor of service ${unit} must be at least two with replicas enabled.";
          }
          {
            assertion =
              cfg.port
              > 0
              && grpcPort > 0
              && gossipPort > 0
              && !lib.elem gossipPort [cfg.port grpcPort]
              && grpcNetwork != "tcp4"
              && !loopback grpcAddress;
            message = "Mimir of service ${unit} needs distinct HTTP, gRPC and memberlist ports and a reachable gRPC listener with replicas enabled.";
          }
          {
            assertion = !(cfg.settings ? memberlist.advertise_port) || settingOr ["memberlist" "advertise_port"] 7946 == gossipPort;
            message = "idr.mimir.settings.memberlist of service ${unit} must advertise bind_port, which its mesh peers can reach.";
          }
        ]
        ++ map replicaS3Assertion ["blocks_storage" "ruler_storage"]
        ++ lib.concatMap replicaRingAssertions (lib.attrValues rings));

    idr.mimir.settings = lib.mkMerge ((map (path: lib.setAttrByPath path ring) (lib.attrValues rings))
      ++ [
        {
          target = mkDefault "all";
          usage_stats.enabled = mkDefault false;
          ingester.ring = {
            replication_factor = mkDefault replicationFactor;
            # Upstream's 15s holds a rollout back until the ring has learnt
            # of the ready replica. A rolling restart gives it the next
            # replica's drain, which still serves in the ring.
            min_ready_duration = mkDefault "0s";
          };
          store_gateway.sharding_ring.replication_factor = mkDefault replicationFactor;
          frontend =
            if cfg.replicas.enable
            then meshAddress
            else {address = mkDefault "::1";};
          ruler.poll_interval = mkDefault "1m";
          # Read-only rules that the deployment gives; a changed directory is
          # read at the next poll, without a restart.
          ruler_storage = {
            backend = mkDefault "local";
            local.directory = mkDefault config.configData.rules.path;
          };
          limits = {
            out_of_order_time_window = mkDefault "${toString outOfOrderWindow}s";
            # One tenant holds what every machine sends. Upstream's limit of
            # 150000 series would refuse new series with a status that the
            # collector does not retry, and its rate of 10000 samples a second
            # would slow the catch-up after an outage; the rate has no value
            # that turns it off.
            max_global_series_per_user = mkDefault 0;
            ingestion_rate = mkDefault 1000000;
            # Upstream keeps no exemplars.
            max_global_exemplars_per_user = mkDefault 100000;
          };
        }
        (lib.mkIf cfg.replicas.enable {
          memberlist = {
            bind_addr = mkDefault ["::"];
            join_members = mkDefault ["dns+${mesh.id}.mesh:${toString gossipPort}"];
            # With ready-only mesh DNS, the first attempt may have no seeds.
            # Begin periodic discovery without waiting through startup backoff.
            max_join_retries = mkDefault 1;
            rejoin_interval = mkDefault "5s";
          };
          blocks_storage.tsdb.flush_blocks_on_shutdown = mkDefault true;
        })
      ]);

    idr.secrets-used = settings.secrets ++ lib.optional cfg.replicas.enable cfg.replicas.psk;
    # Mimir reads its configuration when it starts, so a changed secret
    # restarts it.
    idr.secrets-restarts = settings.restartTargets;

    # A build for another platform cannot run Mimir.
    configData = lib.optionalAttrs (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) {"config-checked".source = checked;};

    process.argv =
      if cfg.replicas.enable && meshAddressFlags != []
      then [startReplica mimir configFile]
      else [mimir "-config.file=${configFile}"];
    # Mimir tells systemd once its modules run, after it has replayed its
    # write-ahead log.
    notificationProtocol.systemd = true;

    systemd.service = {
      description = "Grafana Mimir metrics store ${unit}";
      serviceConfig = {
        DynamicUser = true;
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        # Mimir's data directories are relative to it.
        WorkingDirectory = state;
        RuntimeDirectory = instance;
        UMask = "0077";
        LoadCredential = settings.credentials;
        ExecStartPre = settings.render configFile;
        # The start ends when Mimir is ready or has gone. A limit would kill
        # the replay of a long write-ahead log and start it over.
        TimeoutStartSec = "infinity";
        TimeoutStopSec = lib.mkIf cfg.replicas.enable (mkDefault "15min");
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        # Mimir lists the namespace's interfaces, and logs a warning for each
        # of its rings that cannot. A replica finds its mesh address there.
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallErrorNumber = "EPERM";
        SystemCallFilter = ["@system-service" "~@cpu-emulation" "~@debug" "~@keyring" "~@memlock" "~@obsolete" "~@privileged" "~@setuid"];
      };
    };

    idr.mesh.healthChecks.ready.http = {
      inherit (cfg) port;
      path = "/ready";
    };

    idr.mesh.restartOnAddressChange = lib.mkDefault cfg.replicas.enable;
    idr.mesh.instanceName = lib.mkIf cfg.replicas.enable (lib.mkDefault {generate = true;});
    idr.mesh.rolling.enable = lib.mkIf cfg.replicas.enable (mkDefault true);
    idr.mesh.peers = lib.mkIf cfg.replicas.enable {
      ${mesh.id} = {
        inherit (cfg.replicas) psk;
        inbound = map (port: {
          proto = "tcp";
          inherit port;
        }) [grpcPort gossipPort];
      };
    };

    # Mimir serves its metrics on its API port only.
    idr.telemetry.metrics.mimir = {
      format = "prometheus";
      tcp.port = cfg.port;
    };
  };
}
