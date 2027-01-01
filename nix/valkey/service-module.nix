# Valkey runs valkey-server in the main unit and, with
# Sentinel, a Sentinel beside it as a further unit of the workload, on every
# machine that runs the service, each with a Prometheus exporter; or, with a
# cluster, the service's instances as the nodes of a Valkey Cluster.
# Applications are clients that the service declares, and import the module
# that it has for each.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.valkey;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  s = import ./settings.nix {inherit lib top;};
  secret = top.idr-lib.types.secret;
  # A part of the node's name in the cluster, which the program reads back.
  shardName = types.strMatching "[A-Za-z0-9_.-]{1,64}";
  idr-valkey = lib.getExe (pkgs.callPackage ./programs {});
  server = lib.getExe' cfg.package "valkey-server";
  utils = import "${top.inputs.nixpkgs}/nixos/lib/utils.nix" {
    inherit lib pkgs;
    config = {};
  };

  unit = config.systemd.unitName;
  mesh = config.idr.mesh;
  inherit (mesh) id;
  sentinel = mesh.enable && cfg.sentinel.enable;
  # A member that runs the Sentinel alone, as its main process.
  arbiter = sentinel && cfg.sentinel.arbiter;
  cluster = mesh.enable && cfg.cluster.enable;
  automatic = cluster && cfg.cluster.replicasPerShard != null;
  rebalance = automatic && cfg.cluster.rebalance;
  placement = "valkey-shards";
  replicated = sentinel || cluster;
  exporter = cfg.exporter.enable;
  # The units' dynamic user, of at most 31 characters, as user names are.
  user = top.idr-lib.boundedName {
    prefix = "valkey-";
    name = unit;
  };
  # The exporters' own, which reads none of the units' files.
  exporterUser = top.idr-lib.boundedName {
    prefix = "redis-exporter-";
    name = unit;
  };
  stateDirectory = "valkey/${unit}";
  state = "/var/lib/${stateDirectory}";
  runtime = "/run/valkey/${unit}";
  sentinelRuntime = "/run/valkey/${unit}-sentinel";
  gatewayCluster = "${id}-valkey";

  port = s.scalar cfg.settings "port" 6379;
  tlsPort = s.scalar cfg.settings "tls-port" 0;
  sentinelPort = s.scalar cfg.sentinel.settings "port" 26379;
  busPort = let
    given = s.scalar cfg.settings "cluster-port" 0;
  in
    if given == 0
    then port + 10000
    else given;
  clientPorts = [port tlsPort] ++ lib.optional sentinel sentinelPort;
  ownPorts = clientPorts ++ lib.optional cluster busPort;
  # Ports that are open: a port of 0 is off, and the assertions refuse one
  # out of range.
  inbound = ports:
    top.idr-lib.portRules (map (p: {
      proto = "tcp";
      port = p;
    }) (lib.filter (p: lib.isInt p && p > 0 && p <= 65535) ports));

  # What the exporters' user may run at the server and at the Sentinel:
  # statistics, not the configuration, which holds passwords.
  exporterRules = ["on" "+ping" "+info" "+client|setname" "+command|info" "+latency|latest" "+latency|histogram" "+slowlog|len" "+slowlog|get" "+commandlog|len" "+cluster|info"];
  sentinelExporterRules = ["on" "+ping" "+info" "+client|setname" "+command|info" "+sentinel|masters" "+sentinel|ckquorum" "+sentinel|sentinels" "+sentinel|slaves"];
  exporterOwned = ["redis.addr" "redis.user" "redis.password" "redis.password-file" "web.listen-address"];
  exporterPorts = [cfg.exporter.port] ++ lib.optional sentinel cfg.exporter.sentinelPort;
  # An exporter reaches its server or Sentinel over the workload's loopback,
  # with a password that is new at each start of that unit.
  exporterUnit = description: bound: target: listen: runtimeDirectory: {
    inherit description;
    wantedBy = lib.optional (!mesh.enable) "${bound}.service";
    partOf = ["${bound}.service"];
    after = ["${bound}.service"];
    serviceConfig =
      removeAttrs sandbox ["SupplementaryGroups" "StateDirectory" "StateDirectoryMode"]
      // {
        User = exporterUser;
        Group = exporterUser;
        ExecStart = utils.escapeSystemdExecArgs ([(lib.getExe pkgs.prometheus-redis-exporter)]
          ++ lib.mapAttrsToList (name: value: "--${name}=${
            if lib.isBool value
            then lib.boolToString value
            else toString value
          }") (
            {
              config-command = "-";
              disable-scrape-endpoint = true;
            }
            // cfg.exporter.flags
            // {
              "redis.addr" = "redis://[::1]:${toString target}";
              "redis.user" = "idr-metrics";
              "web.listen-address" = "[::1]:${toString listen}";
            }
          ));
        EnvironmentFile = "${runtimeDirectory}/exporter.env";
      };
  };

  metrics = exporterUnitName: port: {
    format = "prometheus";
    tcp = {
      unit = exporterUnitName;
      address = "::1";
      inherit port;
      path = cfg.exporter.flags."web.telemetry-path" or "/metrics";
    };
  };
  namespace = cfg.exporter.flags.namespace or "redis";
  prefix = lib.optionalString (namespace != "") "${toString namespace}_";
  source = "source=${builtins.toJSON unit}";
  target = "{{ $labels.source }} on {{ $labels.machine }}";
  down = endpoint: metric: let
    selector = ''{${source},endpoint="${endpoint}"}'';
  in "${prefix}${metric}${selector} == 0";
  alerts =
    {
      IdrValkeyDown = {
        expr = let
          selector = ''{${source},endpoint=~"valkey|valkey-sentinel"}'';
        in "up${selector} == 0 or ${prefix}up${selector} == 0";
        for = "5m";
        annotations.summary = "The collector cannot scrape {{ $labels.endpoint }} for ${target}, or the exporter cannot reach it.";
      };
      IdrValkeySnapshotFailed = {
        expr = down "valkey" "rdb_last_bgsave_status";
        for = "5m";
        annotations.summary = "Valkey ${target} failed to save its latest snapshot and may refuse writes.";
      };
    }
    // lib.optionalAttrs sentinel {
      IdrValkeyNoReplica = {
        expr = down "valkey-sentinel" "sentinel_master_ok_slaves";
        for = "5m";
        annotations.summary = "Sentinel for ${target} sees no healthy replica to promote.";
      };
      IdrValkeyNoQuorum = {
        expr = down "valkey-sentinel" "sentinel_master_ckquorum_status";
        for = "5m";
        annotations.summary = "Sentinel for ${target} cannot reach enough voters to fail over.";
      };
    }
    // lib.optionalAttrs cluster {
      IdrValkeyClusterDown = {
        expr = down "valkey" "cluster_state";
        for = "5m";
        annotations.summary = "Valkey ${target} reports that the cluster cannot serve requests.";
      };
    };

  # Users of the server, as the program applies them: the clients, the
  # users that are not, and with gateways `default`, which their health
  # checks log in as, without a password, to ask for the role alone.
  users =
    lib.mapAttrs (_: user: {inherit (user) passwords rules;}) (cfg.clients // cfg.users)
    // lib.optionalAttrs (cfg.gateways != {}) {
      default = {
        passwords = [];
        rules = ["on" "nopass" "-@all" "+role"];
      };
    };
  accepted = lib.concatMap top.idr-lib.passwordOverlap;
  numbered = lib.imap0 (key: entry: entry // {key = toString key;}) (
    lib.concatMap (name: map (secret: {inherit name secret;}) (accepted users.${name}.passwords)) (lib.attrNames users)
    ++ lib.optionals replicated (map (secret: {inherit secret;}) (accepted cfg.memberPasswords))
  );
  keys = name: map (entry: entry.key) (lib.filter (entry: entry.name or null == name) numbered);
  # All passwords in one secret that the program reads: its group, which the
  # units need, stays while there is any password, so that a change applies by
  # reload. The first password and the removal of the last restart the server.
  # It is not in idr.secrets, whose names cannot depend on the passwords: they
  # may themselves be secrets read from there.
  passwords =
    if numbered == []
    then null
    else
      top.idr-lib.secretFrom "svc-${unit}--idr-valkey-passwords" {
        secrets = lib.listToAttrs (map (entry: lib.nameValuePair "VALKEY_PASSWORD_${entry.key}" entry.secret) numbered);
        exec = pkgs.writers.writeNu "valkey-passwords" ''
          $env | transpose name value | where name starts-with "VALKEY_PASSWORD_" | update name {|row| $row.name | str replace "VALKEY_PASSWORD_" ""} | transpose -r -d | to json
        '';
      };
  # The module's defaults, which depend on the settings, and the settings.
  settings =
    {protected-mode = false;}
    // lib.optionalAttrs (tlsPort != 0) {tls-auto-reload-interval = 60;}
    # A stopping primary hands its shard over to a replica in sync.
    // lib.optionalAttrs cluster {shutdown-on-sigterm = "failover";}
    # Rebalancing needs every shard as the mesh placed it, so no shard gives a
    # replica to another that lost its own, also while it has further ones from
    # a shard that is being removed.
    // lib.optionalAttrs automatic {cluster-migration-barrier = 16384;}
    // cfg.settings;
  live = lib.filter s.live (s.given settings);
  settingSecrets = s.secretsIn cfg.settings;
  # A secret's new content applies by CONFIG SET, for which Valkey also reads
  # certificates and keys at the same path again. By itself it misses a chain
  # whose first certificate stays. A changed CA file restarts the server, to
  # end the sessions of clients that it no longer admits.
  reloaded = name: lib.elem name live && (!(s.takesPath name) || lib.elem name ["tls-cert-file" "tls-key-file" "tls-client-cert-file" "tls-client-key-file"]);
  reloadedSecrets = s.secretsIn (lib.filterAttrs (name: _: reloaded name) cfg.settings);
  restartingSecrets = s.secretsIn (lib.filterAttrs (name: _: !(reloaded name)) cfg.settings);
  sentinelSecrets = lib.optionals sentinel (s.secretsIn cfg.sentinel.settings ++ s.secretsIn cfg.sentinel.monitor);
  groups = lib.unique (map (secret: secret.group) (lib.optional (passwords != null) passwords ++ settingSecrets ++ sentinelSecrets));

  # What the units' program reads, at the same path in every generation.
  declaration = {
    version = 1;
    inherit unit server;
    paths = {inherit state runtime sentinelRuntime;};
    inherit port;
    passwords =
      if passwords != null
      then toString passwords.path
      else null;
    persistence = {
      appendonly = s.truthy (s.scalar cfg.settings "appendonly" false);
      dbfilename = s.scalar cfg.settings "dbfilename" "dump.rdb";
      appendfilename = s.scalar cfg.settings "appendfilename" "appendonly.aof";
      appenddirname = s.scalar cfg.settings "appenddirname" "appendonlydir";
    };
    directives = s.directives settings;
    # Directives that a reload sets in the running server.
    inherit live;
    clients =
      lib.mapAttrs (name: user: {
        inherit (user) rules;
        passwords = keys name;
      })
      users;
    # The members' user idr, and where they find each other.
    members = keys null;
    peers = lib.optionalString mesh.enable "/run/idr-mesh/peers/${id}.json";
    sentinel =
      if sentinel
      then {
        port = sentinelPort;
        inherit (cfg.sentinel) initialPrimary arbiter voters;
        quorum = cfg.sentinel.monitor.quorum;
        monitor = s.directivesWith (name: "sentinel ${name} valkey") (removeAttrs cfg.sentinel.monitor ["quorum"]);
        directives = s.directives cfg.sentinel.settings;
      }
      else null;
    automatic =
      if automatic
      then {
        inherit busPort rebalance;
        width = cfg.cluster.replicasPerShard + 1;
        file = "/run/idr-mesh/shared/${id}/${placement}.json";
      }
      else null;
    cluster =
      if cluster && !automatic
      then let
        shards = lib.attrNames cfg.cluster.shards;
        count = lib.max 1 (lib.length shards);
        index = lib.lists.findFirstIndex (shard: shard == cfg.cluster.shard) 0 shards;
      in {
        inherit (cfg.cluster) shard primary shards;
        inherit busPort;
        # The slots that the shard takes when it forms with the cluster.
        share = [(index * 16384 / count) ((index + 1) * 16384 / count - 1)];
      }
      else null;
    exporter =
      if exporter
      then {
        rules = exporterRules ++ cfg.exporter.rules;
        sentinelRules = sentinelExporterRules;
      }
      else null;
  };
  # Valkey refuses a rule at its start: the build refuses it first.
  declarationFile =
    pkgs.runCommand "valkey-${unit}.json" {
      declaration = builtins.toJSON declaration;
      passAsFile = ["declaration"];
    } ''
      ${idr-valkey} check-acl "$declarationPath"
      cp "$declarationPath" "$out"
    '';
  declarationPath = config.configData."valkey.json".path;

  sandbox = {
    User = user;
    Group = user;
    SupplementaryGroups = groups;
    StateDirectory = stateDirectory;
    StateDirectoryMode = "0700";
    # Clients count against it.
    LimitNOFILE = lib.mkDefault 65536;
    Restart = "always";
    RestartSec = "2s";
    # A different on-disk format needs a configuration change or migration.
    RestartPreventExitStatus = 78;
    # Loading a large data set takes as long as it does.
    TimeoutStartSec = "infinity";
  };

  refused = s.among (s.owned ++ lib.optionals replicated s.replication) cfg.settings;
  renamed = lib.filter (command: lib.elem command (s.commands ++ lib.optionals sentinel s.sentinelCommands ++ lib.optionals cluster s.clusterCommands)) (s.renamed cfg.settings);
  sentinelRefused = s.among s.sentinelOwned cfg.sentinel.settings;
  flagsRefused = lib.intersectLists exporterOwned (lib.attrNames cfg.exporter.flags);
  apart =
    lib.optionals sentinel (s.among s.apartFromSentinel cfg.settings ++ s.among s.sentinelApart cfg.sentinel.settings)
    ++ lib.optionals cluster (s.among s.apartFromCluster cfg.settings);
  monitorRefused = s.among s.monitorOwned cfg.sentinel.monitor;
  invalidNames = lib.filter (name: !(s.validName name)) (lib.attrNames cfg.settings ++ lib.attrNames cfg.sentinel.monitor) ++ lib.filter (name: !(s.validSentinelName name)) (lib.attrNames cfg.sentinel.settings);
  nonLiteral = lib.filter (name: !(s.isLiteral cfg.settings name)) s.literal ++ lib.optional (!(s.isLiteral cfg.sentinel.settings "port")) "sentinel.settings.port";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Valkey on ${unit} needs overlapping passwords before changing the active login."
      (lib.filter (s: !top.idr-lib.rotatingPassword s)
        (lib.concatMap (c: lib.take 1 c.passwords) (lib.attrValues users) ++ lib.optionals replicated (lib.take 1 cfg.memberPasswords))))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    top.self.modules.service.envoy-gateways
    # For the option reference: an application's service gets these options
    # from a client's module.
    (lib.modules.importApply ./client-options.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${stateDirectory}";};})
  ];

  options.idr.valkey = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.valkey;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.valkey";
      description = ''
        Valkey, for the server and the Sentinel: 9.0 or later with Sentinel.
        Active defragmentation needs Valkey's own jemalloc:
        `package.override {useSystemJemalloc = false;}`.
      '';
    };

    settings = mkOption {
      type = types.attrsOf s.setting;
      default = {};
      example = {
        appendonly = true;
        maxmemory = "4gb";
        maxmemory-policy = "noeviction";
        save = [
          [3600 1]
          [300 100]
        ];
      };
      description = ''
        Directives of valkey.conf by their names in lower case: a value, a
        list of one line's arguments, or a list of lines; `null` leaves a
        directive out, and booleans are `yes` and `no`. A secret in place of
        an argument gives its file's path to `include` and to directives
        whose names end in `-file` or `-dir`, and its content otherwise.

        The module sets `daemonize`, `supervised`, `dir`, `unixsocket`,
        `aclfile`, `cluster-enabled`, and with Sentinel `replicaof`,
        `primaryuser` and `primaryauth`, with a cluster `primaryuser`,
        `primaryauth`, `cluster-config-file`, `cluster-announce-ip` and
        `cluster-announce-human-nodename`, and refuses them and their older
        names, `user` and `requirepass`, and `rename-command` for the
        commands that it runs. `port`, `tls-port`, `cluster-port`,
        `appendonly`, `dbfilename`, `appendfilename` and `appenddirname` take a
        single literal value. By default, `protected-mode` is `no`, with `tls-port`,
        `tls-auto-reload-interval` is 60 seconds, so that renewed
        certificates apply, with a cluster, `shutdown-on-sigterm` is
        `failover`, and with automatic placement,
        `cluster-migration-barrier` is 16384, so that Valkey moves no
        replica to another shard by itself.

        A new value applies with `CONFIG SET`, without a restart, and so
        does a secret's new content. A restart of the server applies a
        directive given or removed, a module's directive, one that Valkey
        reads only at its start, such as `databases`, `include` or
        `loadmodule`, the literals above, and the new content of a secret
        whose path Valkey reads. The exception is a certificate or key of
        the server or the client pair, which Valkey reads again at a reload.
      '';
    };

    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            example = "a1a1a1a1a1a1";
            description = "Mesh ID of the application's service. It becomes this service's peer, which reaches `port`, `tls-port` and, with Sentinel, the Sentinels. Omit it and `psk` for a local application in the same network namespace.";
          };
          psk = mkOption {
            type = types.nullOr secret;
            default = null;
            description = "WireGuard preshared key between the application's service and this one, as a secret source: the application's machines read it too.";
          };
          passwords = mkOption {
            type = types.listOf secret;
            default = [];
            description = ''
              Passwords that the user logs in with, any of them, as secret
              sources; the application gets the first. Trailing line breaks
              are not part of a password. To change it, add the new password
              after the current one, then move it to the front, then remove
              the old one, each in a deployment of its own.
            '';
          };
          rules = mkOption {
            type = types.listOf s.aclRule;
            default = ["on" "~*" "&*" "+@all"];
            example = ["on" "~orders:*" "&orders:*" "+@all" "-@admin" "+role"];
            description = ''
              The user's ACL rules in order, as `ACL SETUSER` takes them,
              applied after `reset` and its passwords. The default allows what
              Valkey's own default user may do. Passwords come from
              `passwords`, or as `#<sha256>` rules. A change applies by reload.
            '';
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the application's service to import. With `meshId`
              it declares this service as the application's mesh peer with
              the same PSK. It provides the first password as the application's
              secret, which the main unit reads and by default restarts for,
              and sets `idr.valkey-client.${name}`.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          client = cfg.clients.${name};
          valkey = {
            inherit id unit;
            inherit (config.idr.network) namespace;
            peerModule = mesh.peers.${cfg.clients.${name}.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.valkey.clients.${name}.psk for this mesh client.");
            port =
              if port == 0
              then null
              else port;
            tlsPort =
              if tlsPort == 0
              then null
              else tlsPort;
            inherit (cfg.sentinel) voters;
            inherit (cfg.sentinel.monitor) quorum;
            sentinelPort =
              if sentinel
              then sentinelPort
              else null;
            inherit cluster;
          };
        };
      }));
      default = {};
      description = ''
        Applications that use the service, each as an ACL user
        named by its attribute. A client named `default` configures Valkey's
        default user, which otherwise cannot log in. `idr`, `idr-local` and
        `idr-metrics` are the module's own users.
      '';
    };

    users = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          passwords = mkOption {
            type = types.listOf secret;
            default = [];
            description = "Passwords that the user logs in with, any of them; none for a user who logs in by a certificate alone.";
          };
          rules = mkOption {
            type = types.listOf s.aclRule;
            example = ["on" "~orders:*" "+@read"];
            description = "The user's ACL rules in order, as for a client. A change applies by reload.";
          };
        };
      });
      default = {};
      example = lib.literalExpression ''{"urn:idr:group:analysts".rules = ["on" "~orders:*" "+@read"];}'';
      description = ''
        Users without a client module: people who log in on
        `tls-port` by a client certificate whose URI name is the user's
        name, as `tls-auth-clients-user URI` takes it, or programs with
        passwords.
      '';
    };

    gateways = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      example = {public = ["valkey.example.com"];};
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, with
        the server names whose TLS they pass through to `tls-port` of the
        primary, on their `https` listener. Their health checks ask each
        member for its role as the user `default`, which may do nothing
        else.
      '';
    };

    memberPasswords = mkOption {
      type = types.listOf secret;
      default = [];
      description = ''
        Passwords of the members' own user `idr`, with Sentinel or a cluster,
        with which replicas follow their primary, and Sentinels and members
        manage the members and each other. The first is used and all are
        accepted: change it as a client's password.
      '';
    };

    sentinel = {
      enable = lib.mkEnableOption ''
        Sentinel: every instance of the service, on several machines, is a
        member of one deployment, a primary and its replicas, with a Sentinel
        beside each member that fails over to a replica. It needs
        `idr.mesh.peers.<own id>.psk` and `memberPasswords`. Without it or a
        cluster, run the service on one machine
      '';
      voters = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "Number of Sentinels, including arbiters. A primary starts with agreement from a majority and at least the monitor quorum. Starting empty requires every voter.";
      };
      initialPrimary = mkOption {
        type = types.bool;
        default = !cfg.sentinel.arbiter;
        defaultText = lib.literalMD "true on members with data";
        description = "Allow this member to become the first primary. The mesh selects the first eligible instance once.";
      };
      arbiter = lib.mkEnableOption ''
        this member as an arbiter: it runs the Sentinel alone, which votes in
        failovers, and holds no data, so that two members with data suffice
      '';
      monitor = mkOption {
        type = types.attrsOf s.setting;
        default = {};
        example = {
          quorum = 2;
          down-after-milliseconds = 5000;
          failover-timeout = 60000;
        };
        description = ''
          The parameters of the monitored primary, as `SENTINEL SET` takes
          them: `quorum`, 2 by default, and directives that Sentinel reads as
          `sentinel <directive> valkey <arguments>`, such as
          `down-after-milliseconds`, `parallel-syncs` or
          `notification-script`. The values are as in `settings`. The module
          sets `auth-user` and `auth-pass`. A change restarts the Sentinel,
          which keeps its state.
        '';
      };
      settings = mkOption {
        type = types.attrsOf s.setting;
        default = {};
        example = {
          port = 26379;
          "sentinel deny-scripts-reconfig" = true;
        };
        description = ''
          Directives of Sentinel's configuration, as in `settings`; those of
          Sentinel itself as `"sentinel <directive>"`. `port` takes a single
          literal value, 26379 by default. The module sets `dir`,
          `unixsocket`, `aclfile`, `sentinel sentinel-user` and
          `sentinel sentinel-pass`, and keeps Sentinel's state. A change
          restarts the Sentinel.
        '';
      };
    };

    cluster = {
      enable = lib.mkEnableOption ''
        Valkey Cluster: every instance of the service, on several machines,
        is a member of one cluster, whose shards each hold a share of the
        keys, on a primary and its replicas. It needs
        `idr.mesh.peers.<own id>.psk` and `memberPasswords`, and excludes
        Sentinel
      '';
      replicasPerShard = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 1;
        description = ''
          Replicas per primary for automatic placement. Three complete
          shards form the cluster. Later shards join empty. Keep
          the count fixed. With null, assign members explicitly.
        '';
      };
      rebalance = mkOption {
        type = types.bool;
        default = true;
        description = "With automatic placement, transfer slots to newly added shards once their replicas are in sync. Set to false for manual slot allocation.";
      };
      shards = mkOption {
        type = types.attrsOf types.ints.positive;
        default = {};
        example = {
          a = 2;
          b = 2;
          c = 2;
        };
        description = ''
          Number of members of each shard, including its primary, the same
          on every member. Initial shares follow the order of the shard
          names. A shard added later starts without slots.
        '';
      };
      shard = mkOption {
        type = types.nullOr shardName;
        default = null;
        example = "a";
        description = "The shard of this member, one of `shards`.";
      };
      primary = lib.mkEnableOption ''
        this member as its shard's preferred primary: it forms the shard,
        and takes the role back from a replica in sync at its start and at a
        reload. Set it on one member of each shard
      '';
    };

    exporter = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Prometheus metrics of the server and, with Sentinel, of the
          Sentinel, from the Prometheus Valkey & Redis Metrics Exporter in
          the workload, at `/metrics` of `port` and `sentinelPort`. The
          exporters log in as the user `idr-metrics` on the plaintext ports,
          over the workload's loopback.
        '';
      };
      port = mkOption {
        type = types.port;
        default = 9121;
        description = "Port of the server's metrics.";
      };
      sentinelPort = mkOption {
        type = types.port;
        default = 9122;
        description = "Port of the Sentinel's metrics.";
      };
      flags = mkOption {
        type = types.attrsOf (types.oneOf [types.bool types.int types.str]);
        default = {};
        example = {
          include-system-metrics = true;
          check-single-keys = "db0=orders:count";
        };
        description = ''
          Command-line flags of both exporters by name, such as `namespace`
          or `check-keys`. By default, `config-command` is `-`, as
          `idr-metrics` may not read the configuration, which holds
          passwords, and `disable-scrape-endpoint` is true. The module sets
          `redis.addr`, `redis.user`, `redis.password`, `redis.password-file`
          and `web.listen-address`.
        '';
      };
      rules = mkOption {
        type = types.listOf s.aclRule;
        default = [];
        example = ["%R~orders:*" "+select" "+scan" "+type" "+memory|usage" "+strlen"];
        description = ''
          ACL rules of `idr-metrics` at the server, after the module's, which
          allow statistics only: for flags that read keys, such as
          `check-keys`. A change applies by reload.
        '';
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = mesh.enable || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Valkey service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = mesh.enable || (!cfg.sentinel.enable && !cfg.cluster.enable && cfg.gateways == {});
        message = "Valkey service ${unit} needs the mesh for Sentinel, Cluster and Envoy gateways.";
      }
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null) && (client.meshId == null || mesh.enable)) (lib.attrValues cfg.clients);
        message = "Set meshId and psk together for mesh clients of Valkey service ${unit}. Outside the mesh, omit both.";
      }
      {
        assertion = invalidNames == [];
        message = "idr.valkey of service ${unit}: directives are named in lower case, by a word or a module's `<module>.<word>`, in sentinel.settings also as `sentinel <word>`, not ${lib.concatStringsSep ", " invalidNames}.";
      }
      {
        assertion = refused == [] && sentinelRefused == [] && monitorRefused == [] && flagsRefused == [];
        message = "idr.valkey of service ${unit} sets what the module sets: ${lib.concatStringsSep ", " (refused ++ map (name: "sentinel.settings.${name}") sentinelRefused ++ map (name: "sentinel.monitor.${name}") monitorRefused ++ map (name: "exporter.flags.${name}") flagsRefused)}.";
      }
      {
        assertion = renamed == [];
        message = "idr.valkey.settings.rename-command of service ${unit} renames ${lib.concatStringsSep ", " renamed}, which the module or Sentinel runs.";
      }
      {
        assertion = nonLiteral == [];
        message = "idr.valkey.settings of service ${unit}: ${lib.concatStringsSep ", " nonLiteral} take a single literal value.";
      }
      {
        assertion = lib.all lib.isInt [port tlsPort sentinelPort] && lib.isInt cfg.sentinel.monitor.quorum && cfg.sentinel.monitor.quorum > 0;
        message = "idr.valkey of service ${unit}: port, tls-port, the Sentinel's port and its quorum are integers.";
      }
      {
        assertion = lib.all (name: builtins.match "[A-Za-z0-9][A-Za-z0-9_.-]{0,63}" name != null && !(lib.elem name ["idr" "idr-local" "idr-metrics"])) (lib.attrNames cfg.clients);
        message = "idr.valkey.clients of service ${unit}: a client is named by letters, digits, `_`, `.` and `-`, and not idr, idr-local or idr-metrics, which are the module's.";
      }
      {
        assertion = !exporter || (port != 0 && lib.allUnique (lib.filter (p: p != 0) ownPorts ++ exporterPorts));
        message = "idr.valkey.exporter of service ${unit} connects to the plaintext port, which must not be 0, and listens on ports of its own.";
      }
      {
        assertion = !sentinel || config.idr.mesh.instanceName != null;
        message = "Valkey Sentinel requires a mesh instance name.";
      }
      {
        assertion = !sentinel || !(lib.elem "idr-first-copy" [declaration.persistence.dbfilename declaration.persistence.appenddirname declaration.persistence.appendfilename]);
        message = "idr.valkey.settings of service ${unit}: dbfilename, appenddirname and appendfilename must leave ${state}/idr-first-copy for the first copy of a replica's data.";
      }
      {
        assertion = !sentinel || (lib.isInt cfg.sentinel.monitor.quorum && cfg.sentinel.voters >= cfg.sentinel.monitor.quorum);
        message = "idr.valkey.sentinel of service ${unit}: voters must cover the monitor quorum.";
      }
      {
        assertion = !cfg.sentinel.arbiter || (sentinel && !cfg.sentinel.initialPrimary && cfg.gateways == {});
        message = "idr.valkey.sentinel.arbiter of service ${unit} is a Sentinel of a deployment with Sentinel, holds no data to start one with, and has no server for gateways.";
      }
      {
        assertion = !(sentinel && cluster);
        message = "idr.valkey of service ${unit}: Sentinel and a cluster exclude each other.";
      }
      {
        assertion = !replicated || (config.idr.mesh.peers ? ${id} && config.idr.mesh.peers.${id}.psk != null && cfg.memberPasswords != []);
        message = "idr.valkey of service ${unit} needs, with Sentinel or a cluster, idr.mesh.peers.${id}.psk, for the members' connections to each other, and memberPasswords.";
      }
      {
        assertion = !replicated || lib.versionAtLeast cfg.package.version "9.0";
        message = "idr.valkey of service ${unit} needs, with Sentinel or a cluster, Valkey 9.0 or later, for coordinated failovers; idr.valkey.package is ${cfg.package.version}.";
      }
      {
        assertion = !replicated || (port != 0 && (sentinel -> sentinelPort != 0) && (cluster -> busPort <= 65535 && lib.allUnique (lib.filter (p: p != 0) ownPorts)));
        message = "idr.valkey of service ${unit}: members replicate and reach each other on the plaintext port, which must not be 0, Sentinels and the cluster bus on ports of their own.";
      }
      {
        assertion = apart == [];
        message = "idr.valkey of service ${unit}: the module tells members apart by their mesh addresses and connects them on the plaintext port, which ${lib.concatStringsSep ", " apart} would change.";
      }
      {
        assertion = !automatic || (cfg.cluster.shard == null && cfg.cluster.shards == {} && !cfg.cluster.primary);
        message = "idr.valkey.cluster.replicasPerShard of service ${unit} assigns members automatically. Leave shard, shards and primary unset.";
      }
      {
        assertion = !automatic || (lib.isAttrs config.idr.mesh.instanceName && (config.idr.dataDirs.default.path or null) != null);
        message = "Automatic Valkey shards of service ${unit} need a generated mesh name and persistent idr.dataDirs.default.path.";
      }
      {
        assertion = !cluster || automatic || (cfg.cluster.shard != null && lib.all shardName.check (lib.attrNames cfg.cluster.shards) && cfg.cluster.shards ? ${cfg.cluster.shard} && lib.length (lib.attrNames cfg.cluster.shards) <= 16384);
        message = "idr.valkey.cluster of service ${unit}: shards names at most 16384 shards with letters, digits, dots, underscores or hyphens (1–64 characters), and shard is one of them.";
      }
      {
        assertion = lib.all (name: builtins.match "[^[:space:]]{1,255}" name != null && !(lib.elem name ["idr" "idr-local" "idr-metrics"]) && !(cfg.clients ? ${name})) (lib.attrNames cfg.users);
        message = "idr.valkey.users of service ${unit}: a user's name has no spaces, and is neither a client's nor idr, idr-local or idr-metrics.";
      }
      {
        assertion = cfg.gateways == {} || (!cluster && tlsPort != 0 && port != 0 && !(cfg.clients ? default || cfg.users ? default));
        message = "idr.valkey.gateways of service ${unit} need tls-port, the plaintext port for their health checks, no cluster, whose replies name members' mesh addresses, and no client or user named default, which their health checks are.";
      }
    ];

    idr.telemetry = lib.mkIf exporter {
      metrics.valkey = lib.mkIf (!arbiter) (metrics "exporter" cfg.exporter.port);
      metrics.valkey-sentinel = lib.mkIf sentinel (metrics "sentinel-exporter" cfg.exporter.sentinelPort);
      alerts.idr-valkey.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
      alerts.idr-valkey-operations = lib.mkIf (config.idr.telemetry.collecting && !arbiter) {
        rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix {inherit lib unit prefix;});
      };
    };

    idr.valkey.sentinel.monitor.quorum = lib.mkDefault 2;

    # The machine also provides the passwords, as the inputs of their secret.
    idr.secrets-used = lib.optional (passwords != null) passwords ++ settingSecrets ++ sentinelSecrets;
    # Passwords and secrets that CONFIG SET takes apply by reload, and the
    # deployment fails when Valkey refuses them; other secrets by a restart
    # of the unit that reads them.
    idr.secrets-reloads = lib.unique (lib.optional (passwords != null) passwords.reloadTarget ++ map (secret: secret.reloadTarget) reloadedSecrets);
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) (restartingSecrets ++ lib.optionals arbiter sentinelSecrets));
    idr.secrets-restarts-units = lib.mkIf (sentinel && !arbiter) {sentinel = lib.unique (map (secret: secret.restartTarget) sentinelSecrets);};

    configData."valkey.json".source = declarationFile;

    process.argv = [
      idr-valkey
      (
        if arbiter
        then "sentinel"
        else "serve"
      )
      declarationPath
    ];

    systemd.service = {
      description = "Valkey ${unit}";
      # The hand-over of a stopping primary goes through the local Sentinel.
      after = lib.optional (sentinel && !arbiter) "${unit}-sentinel.service";
      # A directive given or left out, or one that Valkey reads only at its
      # start, restarts the server; another value reloads it.
      restartTriggers = [
        (builtins.toJSON {
          inherit (declaration) server port persistence automatic;
          inherit sentinel cluster;
          arbiter = lib.optionalAttrs arbiter {inherit (declaration.sentinel) quorum monitor directives;};
          names = s.given settings;
          directives = lib.filter (directive: !(lib.elem directive.name live)) declaration.directives;
        })
      ];
      reloadTriggers = [
        (builtins.toJSON {
          inherit (declaration) clients exporter members cluster;
          directives = lib.filter (directive: lib.elem directive.name live) declaration.directives;
        })
      ];
      serviceConfig =
        sandbox
        // (
          if arbiter
          then {
            Type = "notify";
            ExecReload = "${idr-valkey} reload ${declarationPath}";
            RuntimeDirectory = ["valkey/${unit}-sentinel"];
          }
          else {
            Type = "notify";
            ExecReload = "${idr-valkey} reload ${declarationPath}";
            ExecStop = "${idr-valkey} stop ${declarationPath}";
            RuntimeDirectory = ["valkey/${unit}"];
            # Valkey stops its own children.
            KillMode = "mixed";
            # A primary hands its role over first, and the data is saved.
            TimeoutStopSec = lib.mkDefault "120s";
          }
        );
    };

    systemd.services = lib.mkMerge [
      (lib.mkIf cluster {
        join = {
          description = "Place of Valkey ${unit} among its members";
          bindsTo = ["${unit}.service"];
          after = ["${unit}.service"];
          serviceConfig =
            removeAttrs sandbox ["StateDirectory" "StateDirectoryMode"]
            // {
              Type = "exec";
              Restart = "on-failure";
              ExecStart = "${idr-valkey} join ${declarationPath}";
            };
        };
      })
      # Proposes a shard as root, on the machine's side of the mesh.
      (lib.mkIf automatic {
        placement = {
          description = "Shard proposals of Valkey ${unit}";
          wantedBy = ["${unit}.service"];
          bindsTo = ["${unit}.service"];
          after = ["${unit}.service"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Type = "exec";
            ExecStart = "${idr-valkey} place ${declarationPath} ${config.idr.mesh.sharedDirectory}";
            Restart = "on-failure";
            RestartSec = "2s";
          };
        };
      })
      (lib.mkIf rebalance {
        rebalance = {
          description = "Slot transfers to new shards of Valkey ${unit}";
          after = ["${unit}.service"];
          partOf = ["${unit}.service"];
          # It reads the declaration only at its start, and a new password of
          # a client moves the members' among the numbered ones.
          restartTriggers = [(builtins.toJSON declaration.members)];
          serviceConfig =
            removeAttrs sandbox ["StateDirectory" "StateDirectoryMode"]
            // {
              RuntimeDirectory = "valkey/${unit}-rebalance";
              ExecStart = "${idr-valkey} rebalance ${declarationPath}";
            };
        };
      })
      (lib.mkIf (sentinel && !arbiter) {
        sentinel = {
          description = "Valkey Sentinel of ${unit}";
          # Sentinel reads the passwords at its start.
          wants = ["idr-secrets-for-${unit}.target"];
          after = ["idr-secrets-for-${unit}.target"];
          restartTriggers = [
            (builtins.toJSON {
              inherit server;
              inherit (declaration.sentinel) quorum monitor directives;
            })
          ];
          serviceConfig =
            sandbox
            // {
              Type = "notify";
              ExecStart = "${idr-valkey} sentinel ${declarationPath}";
              RuntimeDirectory = ["valkey/${unit}-sentinel"];
            };
        };
      })
      (lib.mkIf (exporter && !arbiter) {
        exporter = exporterUnit "Prometheus exporter of Valkey ${unit}" unit port cfg.exporter.port runtime;
      })
      (lib.mkIf (exporter && sentinel) {
        sentinel-exporter =
          exporterUnit "Prometheus exporter of Valkey Sentinel of ${unit}" (
            if arbiter
            then unit
            else "${unit}-sentinel"
          )
          sentinelPort
          cfg.exporter.sentinelPort
          sentinelRuntime;
      })
    ];

    idr.preset.units = lib.mkIf automatic {placement.enable = false;};
    idr.network.restartOnAddressChange = lib.mkDefault replicated;
    idr.network.restartUnitsOnAddressChange = lib.optional (sentinel && !arbiter) "sentinel";
    idr.network.units = lib.optional (!mesh.enable && exporter) "exporter";
    idr.mesh = lib.mkIf mesh.enable {
      shared = lib.optional automatic placement;
      leases = lib.optional rebalance "valkey-rebalance";
      acknowledgements.${placement} = lib.mkIf rebalance {
        unit = "rebalance";
        lease = "valkey-rebalance";
        removeField = "rebalance";
      };
      # A new shard changes no running member's assignment.
      reloadOnShared = lib.mkIf automatic (lib.mkDefault false);
      instanceName = lib.mkIf (sentinel || automatic) (lib.mkDefault {generate = true;});
      initialInstance = lib.mkIf (sentinel && cfg.sentinel.initialPrimary) "valkey-founder";
      units = lib.optional cluster "join" ++ lib.optional rebalance "rebalance" ++ lib.optional (sentinel && !arbiter) "sentinel" ++ lib.optionals exporter (lib.optional (!arbiter) "exporter" ++ lib.optional sentinel "sentinel-exporter");
      peers = lib.mkMerge (
        lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound = inbound clientPorts;
          };
        })
        (lib.filterAttrs (_: client: client.meshId != null) cfg.clients)
        # Replication, and the Sentinels or the cluster bus, which has no
        # password; the role gives the PSK.
        ++ lib.optional replicated {${id}.inbound = inbound ([port] ++ lib.optional sentinel sentinelPort ++ lib.optional cluster busPort);}
        # Gateways connect to the TLS port and check the plaintext one.
        ++ lib.mapAttrsToList (name: _: {${config.idr.envoy.gateways.${name}.id}.inbound = inbound [port tlsPort];}) cfg.gateways
      );
      # Valkey reads renewed certificates by itself, with tls-auto-reload-interval.
      tls.onRenew = lib.mkDefault "none";
      healthChecks.ready = {
        exec = [idr-valkey "ready" declarationPath];
        intervalSeconds = 2;
        timeoutSeconds = 5;
        successThreshold = 1;
      };
      # Members restart one at a time, each once the others are ready; a
      # primary hands its role over as it stops.
      rolling = lib.mkIf replicated {
        enable = lib.mkDefault true;
        drainSeconds = lib.mkDefault 5;
      };
    };

    # People's TLS passes the ingress by its server name, to the member that
    # answers `ROLE` as the primary.
    idr.envoy.gateways = lib.mkIf mesh.enable (
      lib.mapAttrs (_: names: {
        ingress.envoy.resources = {
          listeners = [
            {
              name = "https";
              filter_chains = [
                {
                  name = gatewayCluster;
                  filters = [
                    {
                      name = "envoy.filters.network.tcp_proxy";
                      typed_config = {
                        "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                        stat_prefix = gatewayCluster;
                        cluster = gatewayCluster;
                        # A session may stay idle through a working day.
                        idle_timeout = "86400s";
                      };
                    }
                  ];
                }
              ];
              filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers = [
                {
                  domains = names;
                  on_match.action = {
                    name = gatewayCluster;
                    typed_config = {
                      "@type" = "type.googleapis.com/google.protobuf.StringValue";
                      value = gatewayCluster;
                    };
                  };
                }
              ];
            }
          ];
          clusters = [
            {
              name = gatewayCluster;
              type = "STRICT_DNS";
              dns_lookup_family = "V6_ONLY";
              connect_timeout = "5s";
              # A former primary's sessions end; while no member is the
              # primary, none starts.
              close_connections_on_host_health_failure = true;
              common_lb_config.healthy_panic_threshold.value = 0;
              health_checks = [
                {
                  timeout = "2s";
                  interval = "2s";
                  unhealthy_threshold = 2;
                  healthy_threshold = 1;
                  # `ROLE`, and `master` in the reply, in hexadecimal.
                  tcp_health_check = {
                    send.text = "524f4c450d0a";
                    receive = [{text = "6d6173746572";}];
                  };
                }
              ];
              load_assignment = {
                cluster_name = gatewayCluster;
                endpoints = [
                  {
                    lb_endpoints = [
                      {
                        endpoint = {
                          address.socket_address = {
                            address = "${id}.mesh";
                            port_value = tlsPort;
                          };
                          health_check_config.port_value = port;
                        };
                      }
                    ];
                  }
                ];
              };
            }
          ];
        };
      })
      cfg.gateways
    );
  };
}
