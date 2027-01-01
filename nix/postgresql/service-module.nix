# PostgreSQL runs directly or, on the mesh, through Patroni. Patroni runs
# PostgreSQL, elects the primary through a mesh etcd service and copies it to the
# replicas; the members recognize each other, and the clients, by their mesh
# addresses. A loop unit of the workload applies the declared dynamic
# configuration, roles and databases.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.postgresql;
  shared = import ./shared.nix {inherit top lib config systemdPackage;};
  inherit (shared) pkgs unit instance state runtime pgdata json;
  hostState = "/var/lib/private/${instance}";
  mesh = config.idr.mesh.enable;
  id =
    if mesh
    then config.idr.mesh.id
    else instance;
  prefix = config.idr.mesh.ipv6Prefix;
  members = top.idr-lib.meshRange {
    ipv6Prefix = prefix;
    inherit id;
  };
  apiPort = import ./api-port.nix;
  major = lib.versions.major cfg.package.version;
  etcdHost = "${cfg.etcd.meshId}.mesh:${toString cfg.etcd.port}";
  settingsValue = types.oneOf [types.bool types.int types.float types.str (types.listOf types.str)];
  # The dynamic configuration as declared, with the parameters of every
  # member. A deployment writes it to etcd; Patroni applies it.
  dynamic = lib.recursiveUpdate cfg.patroni.dynamic {
    postgresql.parameters = lib.mapAttrs (_: value:
      if lib.isList value
      then lib.concatStringsSep "," value
      else value)
    cfg.settings;
  };
  patroniConfig = config.idr.secrets.patroni;
  settings = cfg.patroni.settings;
  template = pkgs.writeText "${instance}-patroni.json" (builtins.toJSON (shared.marked (
    if mesh
    then settings
    else lib.recursiveUpdate dynamic settings
  )));
  configure = pkgs.writers.writeNu "idr-postgresql-configure" (builtins.readFile ./scripts/configure.nu);
  prepare = "${configure} ${shared.configFile} ${patroniConfig.path}";
  launch = pkgs.writers.writeNu "idr-postgresql-launch" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.getent pkgs.patroni systemdPackage])];
  } (builtins.readFile ../mesh/await-peer.nu + builtins.readFile ./scripts/launch.nu);
  startup = pkgs.writers.writeNu "idr-postgresql-startup" (builtins.readFile ./scripts/await-leader.nu);
  apply = pkgs.writers.writeNu "idr-postgresql-apply" (builtins.readFile ./scripts/apply.nu);
  roleNames = lib.attrNames cfg.roles;
  metrics = "${state}/metrics.prom";
  patroni = ''endpoint="patroni",scope=${builtins.toJSON id}'';
  alerts =
    {
      IdrPostgresqlApplyFailed = {
        expr = ''idr_postgresql_apply_failing{source=${builtins.toJSON unit},endpoint="files"} == 1'';
        for = "10m";
        annotations.summary = "PostgreSQL ${unit} on {{ $labels.machine }} cannot apply its configuration, roles or databases.";
      };
    }
    // lib.optionalAttrs mesh {
      IdrPostgresqlPrimaryMissing = {
        expr = ''(sum(patroni_primary{${patroni}}) or vector(0)) != 1'';
        for = "2m";
        labels = {
          scope = id;
          severity = "page";
        };
        annotations.summary = "PostgreSQL cluster ${id} reports {{ $value }} primaries.";
      };
      IdrPostgresqlReplicationBehind = {
        expr = ''
          scalar(max(patroni_xlog_location{${patroni}} and patroni_primary{${patroni}} == 1)) -
          patroni_xlog_replayed_location{${patroni}} > 256 * 1024 * 1024
          and patroni_replica{${patroni}} == 1
        '';
        for = "10m";
        annotations.summary = "PostgreSQL {{ $labels.source }} on {{ $labels.machine }} is more than 256 MiB behind the primary.";
      };
    };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    #
    # A replica that lost its data copies the leader again. The only member
    # of a cluster that lost it waits for a leader while etcd knows the
    # cluster: `idr-postgresql <service> patronictl remove <id>` lets it
    # create the cluster anew, by initdb or the bootstrap method. After a
    # loss of etcd's data, the running members elect a leader, which writes
    # the cluster's identity and dynamic configuration back.
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = hostState;};})
    (lib.modules.importApply ./objects.nix top)
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./pgbackrest.nix top)
    (lib.modules.importApply ./gateways.nix top)
    (lib.modules.importApply ./exporter.nix top)
    ./alerts.nix
    # For the option reference; the clients' module imports it.
    ./client-options.nix
  ];

  options.idr.postgresql = {
    extraPlugins = mkOption {
      type = types.functionTo (types.listOf types.package);
      default = _: [];
      defaultText = lib.literalExpression "_: []";
      description = "Additional extension packages as a function of the selected PostgreSQL server, including its major version and pkgs.";
    };

    package = mkOption {
      type = types.package;
      example = lib.literalExpression "pkgs.postgresql_18.withPackages (ps: [ps.pgvector])";
      apply = package: let
        plugins = cfg.extraPlugins package;
      in
        if cfg.oauth.enable || plugins != []
        then package.withPackages (ps: plugins ++ lib.optional cfg.oauth.enable (ps.callPackage ./validator {}))
        else package;
      description = ''
        PostgreSQL, with the extensions that the databases use. Its major
        version is that of the data: a member whose data has another major
        does not start.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 5432;
      description = "PostgreSQL's port on the mesh or in the private network namespace.";
    };

    etcd = {
      meshId = mkOption {
        type = types.strMatching "[0-9a-f]{12}";
        description = "Mesh ID of the application etcd service that stores Patroni's cluster state. Omit outside the mesh.";
      };
      port = mkOption {
        type = types.port;
        default = 2379;
        description = "Client port of the mesh etcd service.";
      };
    };

    settings = mkOption {
      type = types.attrsOf settingsValue;
      default = {};
      example = {
        max_connections = 200;
        shared_preload_libraries = ["pg_stat_statements"];
        work_mem = "16MB";
      };
      description = ''
        PostgreSQL's parameters on every member, as Patroni's dynamic
        `postgresql.parameters`; a list is joined with commas. They apply
        without a restart; a parameter that PostgreSQL reads only at start
        waits for a restart of the member, which Patroni reports as pending.
      '';
    };

    local = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      readOnly = true;
      default = {
        user = instance;
        inherit runtime;
      };
      description = "User and socket directory for local helpers.";
    };

    patroni = {
      apiPort = mkOption {
        type = types.port;
        readOnly = true;
        default = apiPort;
        description = "Port of Patroni's REST API on every member, which tells the primary. Read it to open the port to a client that looks for the primary.";
      };
      settings = mkOption {
        type = types.attrsOf (json [top.idr-lib.types.settingsSecret]);
        default = {};
        example = lib.literalExpression ''
          {
            tags.nofailover = true;
            postgresql.parameters.shared_buffers = "8GB";
            postgresql.pg_hba = ["hostssl all analyst all scram-sha-256"];
          }
        '';
        description = ''
          Patroni's configuration file, where a `settingsSecret` takes a
          secret at any leaf. The module sets the cluster's identity, etcd,
          the REST API's address and allowlist, PostgreSQL's address,
          directories and users, and `bootstrap.dcs`; a different value for
          one of them conflicts. `postgresql.parameters` are this member's
          own, over `settings`. The lines of `postgresql.pg_hba` and
          `pg_ident` follow the module's. A change applies by a reload.
          Outside the mesh only `bootstrap.initdb`, `postgresql.parameters`,
          `postgresql.pg_hba` and `postgresql.pg_ident` apply.
        '';
      };
      dynamic = mkOption {
        type = types.attrsOf (json []);
        default = {};
        example = {
          ttl = 20;
          synchronous_node_count = 2;
        };
        description = ''
          Patroni's dynamic configuration, which it keeps in etcd for every
          member, without `settings`. The module writes it at bootstrap and
          again at every deployment that changes it, keeping an operator's
          `pause`. The primary also reapplies it on takeover and when its
          apply unit restarts. Changes by `patronictl edit-config` last until
          the next application.
        '';
      };
    };

    internal = mkOption {
      type = types.lazyAttrsOf types.raw;
      default = {};
      internal = true;
      description = "What the module's parts give its scripts in postgresql.json.";
    };
  };

  config = {
    assertions =
      [
        {
          assertion = !(lib.elem "postgres" roleNames || lib.elem "replicator" roleNames || lib.elem "rewind" roleNames);
          message = "idr.postgresql.roles of service ${unit} declares postgres, replicator or rewind, which are reserved.";
        }
        {
          # pgBackRest refuses the backups, unless told not to check:
          # archive-check covers every mode, archive-mode-check only `always`.
          assertion = let
            mode = lib.toLower (toString ((dynamic.postgresql.parameters // cfg.patroni.settings.postgresql.parameters).archive_mode or "on"));
            # As the backup command reads them: the later section wins.
            options = lib.mergeAttrsList (map (section: cfg.pgbackrest.settings.${section} or {}) ["global" "global:backup" id "${id}:backup"]);
            skipped = check: lib.elem (options.${check} or true) [false "n"];
          in
            !cfg.pgbackrest.enable
            || skipped "archive-check"
            || (
              if mode == "always"
              then skipped "archive-mode-check"
              # Patroni drops any other spelling of on, such as "y".
              else lib.elem mode ["on" "true" "yes" "1"]
            );
          message = "pgBackRest takes no backups of PostgreSQL service ${unit} with this archive_mode. Set it to on. For always, also set archive-mode-check = false in idr.postgresql.pgbackrest.settings.global.";
        }
      ]
      ++ (
        if !mesh
        then [
          {
            assertion = !lib.elem config.idr.network.namespace ["root" "physical"] && (config.idr.dataDirs.default.path or null) != null;
            message = "Standalone PostgreSQL service ${unit} needs a private idr.network.join namespace and a persistent idr.dataDirs.default.path.";
          }
          {
            assertion = cfg.clients == {} && cfg.gateways == {};
            message = "PostgreSQL service ${unit} needs the mesh for clients and gateways. For local access, declare roles and patroni.settings.postgresql.pg_hba.";
          }
          {
            assertion =
              cfg.patroni.dynamic
              == {}
              && builtins.removeAttrs settings ["bootstrap" "postgresql"] == {}
              && builtins.removeAttrs settings.bootstrap ["initdb"] == {}
              && builtins.removeAttrs settings.postgresql ["parameters" "pg_hba" "pg_ident"] == {};
            message = "PostgreSQL service ${unit} runs without Patroni outside the mesh. Only bootstrap.initdb and postgresql.parameters, pg_hba and pg_ident apply there.";
          }
        ]
        else [
          {
            assertion = config.idr.mesh.instanceName != null || cfg.patroni.settings ? name;
            message = "PostgreSQL service ${unit} needs idr.mesh.instanceName or idr.postgresql.patroni.settings.name.";
          }
          {
            assertion = cfg.port != apiPort;
            message = "PostgreSQL and Patroni of service ${unit} cannot both listen on port ${toString apiPort}.";
          }
          {
            assertion = cfg.etcd.meshId != id;
            message = "PostgreSQL service ${unit} needs a separate etcd service as a mesh peer.";
          }
          {
            assertion =
              !(cfg.patroni.settings ? etcd)
              && cfg.patroni.settings.etcd3.hosts
              == [etcdHost]
              && lib.intersectLists ["host" "proxy" "srv" "url"] (lib.attrNames cfg.patroni.settings.etcd3) == [];
            message = "PostgreSQL service ${unit} takes Patroni's etcd endpoint from idr.postgresql.etcd.";
          }
        ]
      );

    idr.postgresql.patroni.dynamic = lib.mkIf mesh {
      # A failover promotes the synchronous replica alone, which has every
      # acknowledged commit; without a replica, the primary writes alone.
      synchronous_mode = lib.mkDefault true;
      # The primary keeps writing while etcd is out of reach, as long as it
      # reaches every member; a cluster of one always does.
      failsafe_mode = lib.mkDefault true;
      postgresql.use_pg_rewind = lib.mkDefault true;
    };

    idr.postgresql.patroni.settings = lib.mkMerge [
      {
        # The service's user is postgres over the socket.
        postgresql = {
          # Patroni uses the first directory for its own connections.
          parameters.unix_socket_directories = runtime + lib.optionalString cfg.exporter.enable ",${shared.exporterSocket}";
          pg_hba = lib.mkBefore (["local all postgres peer map=idr"]
            ++ lib.optionals mesh [
              "local replication replicator peer map=idr"
              "host replication replicator ${members} trust"
              "host postgres rewind ${members} trust"
            ]);
          pg_ident = lib.mkBefore (["idr ${instance} postgres"] ++ lib.optional mesh "idr ${instance} replicator");
        };
        # Without a locale in the unit's environment, initdb would make a
        # SQL_ASCII cluster.
        bootstrap.initdb = lib.mkDefault ["data-checksums" {encoding = "UTF8";} {locale = "C.UTF-8";}];
      }
      (lib.mkIf mesh {
        scope = id;
        namespace = "/idr/postgresql/${prefix}/";
        log.format = lib.mkDefault "%(levelname)s: %(message)s";
        etcd3 = {
          hosts = [etcdHost];
          # Let mesh DNS select ready voters, including after an address change.
          use_proxies = true;
        };
        # GET requests answer anyone who reaches the port; the members and the
        # loop units change the cluster.
        restapi = {
          listen = "[::]:${toString apiPort}";
          allowlist = [members "::1"];
        };
        postgresql = {
          listen = "*:${toString cfg.port}";
          data_dir = pgdata;
          # Patroni writes postgresql.conf, pg_hba.conf and pg_ident.conf here,
          # outside the data and its backups. Its postgresql.conf includes the
          # one that initdb wrote, which a copy of the data has too.
          config_dir = runtime;
          custom_conf = "${pgdata}/postgresql.conf";
          pgpass = "${runtime}/pgpass";
          use_unix_socket = true;
          use_unix_socket_repl = true;
          # Without passwords: the members recognize each other by their mesh
          # addresses, and Patroni connects to its own over the socket.
          authentication = {
            superuser.username = "postgres";
            replication.username = "replicator";
            rewind.username = "rewind";
          };
          parameters = {
            # Keep archiving ready for a new command on reload. Patroni gives
            # local parameters precedence over the cluster's, even defaults.
            archive_mode = lib.mkIf (!(dynamic.postgresql.parameters ? archive_mode)) (lib.mkDefault "on");
            archive_command = lib.mkIf (!(dynamic.postgresql.parameters ? archive_command)) (lib.mkDefault "true");
          };
          # A former primary that pg_rewind cannot rewind copies the leader
          # again: in synchronous mode it holds no acknowledged commit that
          # the leader lacks.
          remove_data_directory_on_rewind_failure = lib.mkDefault true;
        };
        bootstrap.dcs = dynamic;
        watchdog.mode = lib.mkDefault "off";
      })
    ];

    idr.secrets.patroni = shared.rendered "json" template cfg.patroni.settings;
    idr.secrets-used = shared.secretsIn cfg.patroni.settings;
    # Patroni rereads its file on a reload, the etcd credentials too.
    idr.secrets-reloads = [patroniConfig.reloadTarget];

    # The loops read it at each pass, so that a deployment needs not restart
    # them.
    configData."postgresql.json".text = builtins.toJSON ({
        inherit dynamic metrics major;
        api =
          if mesh
          then "http://localhost:${toString apiPort}"
          else null;
        # For the wrapper, which runs programs as the service's user, and its
        # upgrade, which reads them from the configuration that the machine
        # boots next too.
        inherit instance pgdata;
        bin = "${cfg.package}/bin";
        scope = id;
        initdb = map (option:
          if lib.isString option
          then "--${option}"
          else lib.concatStrings (lib.mapAttrsToList (name: value: "--${name}=${toString value}") option))
        cfg.patroni.settings.bootstrap.initdb;
        environment = {
          PGHOST = runtime;
          PGPORT = toString cfg.port;
          PGUSER = "postgres";
          PGDATABASE = "postgres";
          PATRONICTL_CONFIG_FILE = patroniConfig.path;
          PSQL_HISTORY = "/dev/null";
        };
      }
      // cfg.internal);

    # A reload must not end the launcher while it waits for etcd. Patroni
    # reads its configuration after that and handles the signal itself.
    process.argv =
      if !mesh
      then [
        "${cfg.package}/bin/postgres"
        "-D"
        pgdata
        "-p"
        (toString cfg.port)
        "-c"
        "config_file=${runtime}/postgresql.conf"
        "-c"
        "hba_file=${runtime}/pg_hba.conf"
        "-c"
        "ident_file=${runtime}/pg_ident.conf"
      ]
      else
        [(lib.getExe' pkgs.coreutils "env") "--ignore-signal=HUP" launch patroniConfig.path pgdata major (toString cfg.port) (toString apiPort) cfg.etcd.meshId]
        ++ lib.optional (!(cfg.patroni.settings ? name)) "--mesh-name";

    systemd.service = {
      description = "PostgreSQL member of ${unit}";
      # The wrapper's programs too.
      path = [cfg.package] ++ lib.optional mesh pkgs.patroni;
      # A switch of topology must never promote an isolated replica or
      # let Patroni overwrite a standalone database.
      unitConfig.AssertPathExists = "!${hostState}/${
        if mesh
        then "standalone"
        else "pgdata"
      }";
      # Patroni keeps the programs that it started with: another package, as
      # a minor update, restarts the member.
      environment.PATRONI_POSTGRESQL_BIN_DIR = lib.mkIf mesh "${cfg.package}/bin";
      serviceConfig = {
        # PostgreSQL can compile query plans with LLVM.
        MemoryDenyWriteExecute = false;
        User = instance;
        Group = instance;
        SupplementaryGroups = [patroniConfig.group];
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        # A mode would apply to the mesh's readiness directory too, which the
        # mesh agent reads. Patroni writes its files outside the data with the
        # umask instead.
        RuntimeDirectory = [instance];
        RuntimeDirectoryMode = lib.mkIf (!mesh) "0700";
        ExecStartPre = lib.optional (!mesh) prepare;
        Type = "notify";
        NotifyAccess = "all";
        # The start can last through Patroni's copy of the leader or a
        # restore, which a timeout would cancel and begin anew.
        TimeoutStartSec = "infinity";
        ExecReload = lib.optional (!mesh) "${prepare} --reload" ++ ["${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID"];
        KillSignal = lib.mkIf (!mesh) "SIGINT";
        # Patroni stops PostgreSQL, and a primary hands over to the
        # synchronous replica, as soon as it gets SIGTERM.
        KillMode = "mixed";
        TimeoutStopSec = 300;
        # The data's major differs from the package's.
        RestartPreventExitStatus = 78;
      };
    };

    idr.network.restartOnAddressChange = lib.mkIf mesh (lib.mkDefault true);
    idr.network.units = lib.optional (!mesh) "apply";
    idr.mesh = lib.mkIf mesh {
      instanceName = lib.mkDefault {generate = true;};
      peers.${cfg.etcd.meshId}.dependency = lib.mkDefault true;
      # Replication, rewinds and Patroni's API among the members, with the
      # PSK that the role gives them.
      peers.${id} = {
        inbound = {
          postgresql = {
            proto = "tcp";
            inherit (cfg) port;
          };
          patroni = {
            proto = "tcp";
            port = apiPort;
          };
        };
      };
      # Ready once it leads, or replicates within the lag: peers resolve the
      # service to the primary and the replicas that are close to it.
      healthChecks.patroni.http = lib.mkDefault {
        port = apiPort;
        path = "/readiness?lag=16MB";
      };
      startupCheck = ["${startup}" "http://localhost:${toString apiPort}"];
      rolling = {
        enable = true;
        # A draining primary would leave the mesh's names while it is still
        # the only one that writes; Patroni hands over when it stops.
        drainSeconds = lib.mkDefault 0;
      };
      units = ["apply"];
    };

    idr.telemetry.alerts.idr-postgresql.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    idr.telemetry.metrics = {
      patroni = lib.mkIf mesh {
        format = "prometheus";
        tcp = {
          address = "::1";
          port = apiPort;
          interval = "10s";
        };
      };
      postgresql = {
        format = "prometheus";
        file = metrics;
      };
    };

    # The loop runs as the member's user, beside it in the workload, and
    # reaches its socket and API.
    systemd.services.apply = {
      description = "Configuration, roles and databases of ${unit}";
      wantedBy = lib.optional (!mesh) "${unit}.service";
      partOf = lib.optional (!mesh) "${unit}.service";
      after = lib.optional (!mesh) "${unit}.service";
      environment = {
        PGHOST = runtime;
        PGPORT = toString cfg.port;
        PGUSER = "postgres";
        PGDATABASE = "postgres";
      };
      path = [cfg.package];
      serviceConfig = {
        ExecStart = "${apply} ${shared.configFile}";
        # A stopped member reports nothing, rather than its last state.
        ExecStopPost = "${lib.getExe' pkgs.coreutils "rm"} -f ${metrics}";
        MemoryDenyWriteExecute = false;
        User = instance;
        Group = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
