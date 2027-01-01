# The main unit runs a tablet server. The selected nodes also run a master.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.yugabytedb;
  mesh = config.idr.mesh;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};

  unit = config.systemd.unitName;
  name = "idr-yugabytedb-${unit}";
  # A user's name has at most 31 characters.
  user = top.idr-lib.boundedName {
    prefix = "idr-yb-";
    name = unit;
    preferred = name;
  };
  state = "/var/lib/${name}";
  runtime = "/run/${name}";

  address = "@address@";

  # A flag's value: a list is one CSV value, as the `_csv` flags take, and
  # a secret, also as a list's element, is its file's content, which the
  # node's start reads.
  secretValue = top.idr-lib.types.settingsSecret;
  flagValue = types.oneOf [types.bool types.int types.float types.str (types.listOf (types.either types.str secretValue)) secretValue];
  render = value:
    if top.idr-lib.isSecret value
    then {file = toString value.path;}
    else if lib.isBool value
    then lib.boolToString value
    else if lib.isList value
    then {csv = map render value;}
    else toString value;
  # The YSQL authentication rules, which have a flagfile of their own.
  rules = lib.genAttrs ["ysql_hba_conf_csv" "ysql_ident_conf_csv"] (flag: cfg.settings.tserver.${flag} or []);
  # YSQL writes its messages in English, which the journal stage knows. First,
  # so that an entry of the operator's wins. Not beside the older ysql_pg_conf,
  # which YugabyteDB reads only while this flag is empty, nor into a secret.
  english = flags: let
    given = flags.ysql_pg_conf_csv or [];
  in
    flags
    // lib.optionalAttrs (!(flags ? ysql_pg_conf) && !top.idr-lib.isSecret given) {
      ysql_pg_conf_csv =
        if lib.isList given
        then ["lc_messages=C"] ++ given
        else lib.concatStringsSep "," (["lc_messages=C"] ++ lib.optional (given != "") given);
    };
  settings = cfg.settings // {tserver = english (removeAttrs cfg.settings.tserver (lib.attrNames rules));};
  secretsOf = flags: lib.filter top.idr-lib.isSecret (lib.flatten (lib.attrValues flags));
  flagSecrets = secretsOf settings.master ++ secretsOf settings.tserver;
  ruleSecrets = secretsOf rules;
  enabled = flag: (cfg.settings.tserver.${flag} or true) != false;
  ysql = enabled "enable_ysql";
  ycql = enabled "start_cql_proxy";

  daemon = flags: {flags = lib.mapAttrs (_: render) flags;};
  # Flags that apply without a restart: running masters follow their Raft
  # configuration and tablet servers the masters' heartbeats, so the
  # addresses of the masters matter only at a start; the tablet server
  # rereads the YSQL authentication files on a reload.
  # `<database> <user> <method> [options]`, split after the user.
  hbaRule = line: builtins.match "[[:space:]]*([^[:space:]]+[[:space:]]+[^[:space:]]+)[[:space:]]+([^[:space:]].*)" line;
  gatewayCluster = "${mesh.id}-ysql";
  runtimeFlags = ["master_addresses" "tserver_master_addrs"] ++ lib.attrNames rules;
  digest = value: builtins.hashString "sha256" (builtins.toJSON value);
  restartDigest = kind: digest (removeAttrs (daemon settings.${kind}).flags runtimeFlags);
  reloadDigest = digest (daemon rules);

  node = lib.getExe (pkgs.writers.writeNuBin "idr-yugabytedb-node" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.curl pkgs.coreutils pkgs.getent pkgs.iproute2 systemdPackage])];
  } (builtins.readFile ../telemetry/scheduled-backup.nu + "\n" + builtins.readFile ./node.nu));
  systemctl = lib.getExe' systemdPackage "systemctl";
  # The node's mount namespace carries its mesh resolver. Discovery writes
  # the endpoints before either daemon can start in a forming cluster.
  restartCheck = pkgs.writers.writeNu "idr-yugabytedb-restart" ''
    if not ("${endpoints}" | path exists) { return }
    let pid = ^${systemctl} show --property=MainPID --value ${unit}.service | str trim
    exec ${lib.getExe' pkgs.util-linux "nsenter"} --target $pid --mount --net -- ${node} restart-check ${endpoints} ${files.master} ${runtime}-master ${masterDigest} ${toString cfg.quorumCheckTimeoutSeconds} ${toString cfg.replicaCatchUpSeconds}
  '';
  discovery = "${unit}-discover.service";
  files = lib.mapAttrs (file: _: config.configData."${file}.json".path) {
    node = null;
    master = null;
    tserver = null;
    rules = null;
  };

  inherit (config.idr.telemetry) collecting;
  metricsFile = "${runtime}-metrics/yugabytedb.prom";
  own = "source=${builtins.toJSON unit}";
  meshPrefix = lib.removeSuffix "::" (top.idr-lib.envoySourceRange mesh).address_prefix;
  # The members of a cluster report under its mesh prefix, which includes the
  # service's ID.
  report = lib.optionalString collecting " --report=${
    if mesh.enable
    then meshPrefix
    else "standalone"
  }";
  endpoints = "/run/${name}-endpoints.json";
  rulesFlagfile = "/run/${name}-auth.flags";
  writeRules = "+${node} rules ${files.rules} ${rulesFlagfile} ${user}";
  # The units of the node share one user and its state directory.
  common = {
    MemoryDenyWriteExecute = false;
    User = user;
    StateDirectory = name;
    StateDirectoryMode = "0700";
    LimitNOFILE = 1048576;
  };
  daemonService = {
    # The preparation command uses sys net to verify the mesh address.
    RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
    Type = "exec";
    SupplementaryGroups = lib.unique (map (secret: secret.group) flagSecrets);
    TimeoutStartSec = "15min";
    TimeoutStopSec = "5min";
  };
  masterUnit =
    common
    // daemonService
    // {
      ExecStart = "${lib.getExe' cfg.package "yb-master"} --flagfile=${runtime}-master/master.flags";
      ExecStartPost = "${node} join ${endpoints} ${runtime}-master";
      RuntimeDirectory = "${name}-master";
    };
  # The master's flagfile records its unit, so that discovery finds a master
  # that runs another one.
  masterDigest = digest masterUnit;
  master =
    masterUnit
    // {
      ExecStartPre = "${node} prepare-master ${endpoints} ${files.master} ${runtime}-master ${masterDigest}";
    };

  # SQL that the reconciler runs as the superuser. A role that it creates or
  # declares carries the comment `managed by IDR`; one that is no longer
  # declared loses its login and password. Databases stay.
  identifier = text: ''"${lib.replaceStrings [''"''] [''""''] text}"'';
  literal = text: "'${lib.replaceStrings ["'"] ["''"] text}'";
  # A clause of SQL's options, as `KEY value`; `bool` tells how a boolean is
  # written.
  clause = bool: key: value:
    if lib.isBool value
    then bool key value
    else if lib.isInt value
    then "${key} ${toString value}"
    else "${key} ${literal value}";
  passwordRoles = lib.filterAttrs (_: role: role.password != null) cfg.ysql.roles;
  variable = role: "IDR_PW_${builtins.substring 0 16 (builtins.hashString "sha256" role)}";
  roles = lib.attrNames cfg.ysql.roles;
  managed = literal "managed by IDR";
  # Every attribute that ALTER ROLE sets, over SQL's defaults, so that one
  # that is no longer declared returns to its default.
  attributes = name: role:
    {
      SUPERUSER = false;
      CREATEDB = false;
      CREATEROLE = false;
      INHERIT = true;
      LOGIN = cfg.clients ? ${name} || role.password != null;
      REPLICATION = false;
      BYPASSRLS = false;
      "CONNECTION LIMIT" = -1;
      "VALID UNTIL" = "infinity";
    }
    // lib.mapAttrs' (key: lib.nameValuePair (lib.toUpper key)) role.options;
  roleClauses = name: role:
    lib.concatStringsSep " " (lib.mapAttrsToList (clause (key: value:
      if value
      then key
      else "NO${key}")) (attributes name role));
  columns = {
    SUPERUSER = "rolsuper";
    CREATEDB = "rolcreatedb";
    CREATEROLE = "rolcreaterole";
    INHERIT = "rolinherit";
    LOGIN = "rolcanlogin";
    REPLICATION = "rolreplication";
    BYPASSRLS = "rolbypassrls";
    "CONNECTION LIMIT" = "rolconnlimit";
    "VALID UNTIL" = "rolvaliduntil";
  };
  # Whether a role without a password differs from its declaration, by the
  # columns of pg_authid; a clause without a column always tells so. A
  # password cannot be compared, so a role with one is set each time.
  differs = name: role: let
    declared = attributes name role;
    keys = lib.attrNames declared;
    sqlValue = value:
      if lib.isBool value
      then lib.boolToString value
      else if lib.isInt value
      then toString value
      else literal value;
  in
    if lib.all (key: columns ? ${key}) keys
    then "(${lib.concatMapStringsSep ", " (key: columns.${key}) keys}, rolpassword IS NULL) IS DISTINCT FROM (${lib.concatMapStringsSep ", " (key: sqlValue declared.${key}) keys}, true)"
    else "true";
  script = lib.concatLines (
    map (role: "SELECT ${literal "CREATE ROLE ${identifier role}"} WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = ${literal role})\\gexec") roles
    # A DDL statement conflicts with those of other nodes that run at the
    # same time: one that would change nothing does not run.
    ++ map (role: "SELECT ${literal "COMMENT ON ROLE ${identifier role} IS ${managed}"} FROM pg_roles WHERE rolname = ${literal role} AND shobj_description(oid, 'pg_authid') IS DISTINCT FROM ${managed}\\gexec") roles
    # The server would otherwise log the text of a password statement that
    # fails or runs long, and keep it in its statement statistics.
    ++ lib.optionals (passwordRoles != {}) [
      "SET log_min_error_statement = panic;"
      "SET log_min_duration_statement = -1;"
      "SET log_statement = 'none';"
      "SET pg_stat_statements.track_utility = off;"
    ]
    ++ lib.concatLists (lib.mapAttrsToList (role: declared:
      if declared.password == null
      then ["SELECT ${literal "ALTER ROLE ${identifier role} WITH ${roleClauses role declared} PASSWORD NULL"} FROM pg_authid WHERE rolname = ${literal role} AND ${differs role declared}\\gexec"]
      else [
        "\\getenv password ${variable role}"
        "ALTER ROLE ${identifier role} WITH ${roleClauses role declared} PASSWORD :'password';"
      ])
    cfg.ysql.roles)
    ++ ["SELECT format('ALTER ROLE %I NOLOGIN PASSWORD NULL', rolname) FROM pg_authid WHERE shobj_description(oid, 'pg_authid') = ${managed} AND rolname <> ALL (ARRAY[${lib.concatMapStringsSep ", " literal roles}]::text[]) AND (rolcanlogin OR rolpassword IS NOT NULL)\\gexec"]
    ++ lib.concatLists (lib.mapAttrsToList (database: declared: let
        options = lib.concatMapStrings (clause: " ${clause}") (lib.mapAttrsToList (clause (key: value: "${key} ${lib.boolToString value}")) declared.options);
        create = "CREATE DATABASE ${identifier database} WITH OWNER ${identifier declared.owner}${options}";
      in [
        "SELECT ${literal create} WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = ${literal database})\\gexec"
        "SELECT ${literal "ALTER DATABASE ${identifier database} OWNER TO ${identifier declared.owner}"} FROM pg_database JOIN pg_roles ON pg_roles.oid = datdba WHERE datname = ${literal database} AND rolname <> ${literal declared.owner}\\gexec"
      ])
      cfg.ysql.databases)
    ++ lib.concatLists (lib.mapAttrsToList (database: declared:
      lib.optionals (declared.sql != "") [
        "\\connect ${identifier database}"
        declared.sql
      ])
    cfg.ysql.databases)
  );
  plan = pkgs.writeText "${name}-reconcile.json" (builtins.toJSON {
    report =
      if mesh.enable
      then "/run/idr-mesh-readiness/${unit}/status.json"
      else null;
    script =
      if ysql
      then pkgs.writeText "${name}-reconcile.sql" script
      else null;
    passwords = lib.mapAttrs' (role: declared: lib.nameValuePair (variable role) (toString declared.password.path)) passwordRoles;
    inherit (cfg) placement;
    replicationFactor = toString cfg.settings.master.replication_factor;
  });
  backups = cfg.backup.schedule != null;
  helpers = ["master" "reconcile"] ++ lib.optional collecting "metrics" ++ lib.optional backups "backup";

  tcp = port: {
    proto = "tcp";
    inherit port;
  };
  newlines = value: lib.any (element: lib.isString element && (lib.hasInfix "\n" element || lib.hasInfix "\r" element)) (lib.toList value);
  clientIds = lib.mapAttrsToList (_: client: client.meshId) cfg.clients;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "YSQL on ${unit} accepts one password per role. Give clients a second role before changing their login."
      (lib.mapAttrsToList (_: role: role.password) passwordRoles))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    top.self.modules.service.envoy-gateways
    # For the option reference: an application's service gets these options
    # from a client's module.
    (lib.modules.importApply ./client-options.nix top)
  ];

  options.idr.yugabytedb = {
    local = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      default = {inherit user runtime;};
      description = "User and socket parent directory for local YSQL helpers.";
    };
    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix {};
      defaultText = lib.literalMD "IDR's `yugabyte_2026_1`";
      description = ''
        YugabyteDB release of both daemons and of the programs that the
        node's units run. A change restarts the nodes in turn; once every
        node runs the new release, finish the upgrade with
        `idr-yugabytedb <service> yb-admin finalize_upgrade`.
      '';
    };
    masters = mkOption {
      type = types.ints.positive;
      example = 3;
      description = "Number of masters the cluster selects at first start. Keep this count the same on every node and across deployments. Outside the mesh there is one master.";
    };
    quorumCheckTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 10;
      description = ''
        Timeout for each `yb-admin are_nodes_safe_to_take_down` request.
        A missing peer can keep the request open while this node is
        withdrawn from traffic. Allow for the master's response buffer
        (two seconds by default). The mesh admission timeout bounds the
        whole restart check, including retries and leadership handoff.
      '';
    };
    replicaCatchUpSeconds = mkOption {
      type = types.ints.unsigned;
      default = 120;
      description = ''
        How long a restart waits while every server answers but replicas
        of this node's tablets lag, as after another node's start, or the
        leading master does not know this node's tablets yet, as after a
        change of the leader. The node takes no new clients meanwhile.
      '';
    };
    location = mkOption {
      type = types.nullOr (types.strMatching "[^.]+[.][^.]+[.][^.]+");
      default = null;
      example = "dc.eu.a";
      description = "This node's cloud, region and zone, as `<cloud>.<region>.<zone>`: the `placement_cloud`, `placement_region` and `placement_zone` of both daemons. Upstream's defaults when null.";
    };
    placement = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "dc.eu.a,dc.eu.b,dc.eu.c";
      description = ''
        The cluster's placement, as the `<placement_info>` argument of
        `yb-admin modify_placement_info`, which the node applies with the
        master's `replication_factor` at its start and at each change. Null
        leaves the placement as it is.
      '';
    };
    settings = lib.genAttrs ["master" "tserver"] (kind:
      mkOption {
        type = types.attrsOf flagValue;
        default = {};
        example = lib.literalExpression (
          if kind == "master"
          then "{ replication_factor = 5; }"
          else ''{ ysql_pg_conf_csv = ["log_min_duration_statement=1000"]; }''
        );
        description = ''
          Flags of yb-${kind}, by name without dashes. A list is one CSV
          value, each element quoted, as the `_csv` flags take; a secret,
          also as a list's element, stands for its file's content. Flags
          that the module sets, such as addresses and directories, change
          only with `lib.mkForce`. A change
          restarts the nodes in turn${lib.optionalString (kind == "tserver") ", except one of `ysql_hba_conf_csv` and `ysql_ident_conf_csv`, which the tablet servers apply at once. The module adds a line to `ysql_hba_conf_csv` before those given here for each client, and one that refuses `yugabyte` over the network"}.
        '';
      });
    ysql = {
      roles = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            password = mkOption {
              type = types.nullOr top.idr-lib.types.secret;
              default = null;
              description = ''
                The role's password, for a login that a line of
                `ysql_hba_conf_csv` or upstream's last line `host all all all
                scram-sha-256` lets authenticate by password; null removes it.
                A role has one password: to rotate it without downtime, move
                the application to a new role.
              '';
            };
            options = mkOption {
              type = types.attrsOf (types.oneOf [types.bool types.int types.str]);
              default = {};
              example = {
                "CONNECTION LIMIT" = 50;
                CREATEROLE = true;
              };
              description = ''
                Clauses of `ALTER ROLE … WITH`, over SQL's defaults: `true` gives
                `KEY`, `false` gives `NOKEY`, a number or text `KEY value`. They
                are all applied each time, so a clause that is no longer
                declared returns to its default. `LOGIN` is true by default for
                clients and roles with a password.
              '';
            };
          };
        });
        default = {};
        description = "YSQL roles that the module creates and keeps as declared, besides those of `clients`. A role that is no longer declared loses its login and password.";
      };
      databases = mkOption {
        type = types.attrsOf (types.submodule ({name, ...}: {
          options = {
            owner = mkOption {
              type = types.str;
              default = name;
              defaultText = lib.literalMD "the database's name";
              description = "The role that owns the database: one of `ysql.roles` or `clients`, or `yugabyte`.";
            };
            options = mkOption {
              type = types.attrsOf (types.oneOf [types.bool types.int types.str]);
              default = {};
              example = {colocation = true;};
              description = "Clauses of `CREATE DATABASE`, used only when the database is created: a number or text gives `KEY value`, a boolean `KEY true` or `KEY false`.";
            };
            sql = mkOption {
              type = types.lines;
              default = "";
              example = "CREATE EXTENSION IF NOT EXISTS pgcrypto;";
              description = "SQL that the superuser runs in the database each time the roles and databases are applied, after they exist. It must succeed again on its own result.";
            };
          };
        }));
        default = {};
        description = "YSQL databases that the module creates, besides those of `clients`. They stay when no longer declared.";
      };
    };
    gateways = mkOption {
      type = types.attrsOf (types.submodule {
        options.hba = mkOption {
          type = types.listOf types.str;
          example = [''shop analysts,support jwt map=idp jwt_jwks_url=https://auth.example.com/jwks.json jwt_issuers=https://auth.example.com jwt_audiences=yugabyte jwt_matching_claim_key=groups''];
          description = ''
            Rules for the connections through the gateway, as lines of
            `ysql_hba_conf_csv` without their type and address, `<database>
            <user> <method> [options]`: the module adds `host` and the
            gateway's mesh range.
          '';
        };
      });
      default = {};
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, that
        lead people to YSQL on any node: each name of the entry's
        `ingress.certificates`, by libpq's `sslnegotiation=direct`, on the
        ingress's `postgresql` listener.
      '';
    };

    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            example = "a1a1a1a1a1a1";
            description = ''
              Mesh ID of the application's service. It logs in as the role
              of the client's name from its own mesh addresses, without a
              password; YSQL's connection manager, which hides the client's
              address, refuses it then.
            '';
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key between the cluster and the application's service, as a secret source, which the application's machine provides too.";
          };
          database = mkOption {
            type = types.str;
            default = name;
            defaultText = lib.literalMD "the client's name";
            description = "The database that the client connects to. It is declared in `ysql.databases`, owned by the role of its name if there is one, else by the client. The client also connects to every other database that its role owns.";
          };
          ycql = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the application may also reach YCQL, which by upstream's default lets in anyone who reaches it.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the application's service to import: it peers the
              service with the cluster and gives it
              `idr.yugabytedb-client.<name>`, and its main unit `PGHOST`,
              `PGPORT`, `PGUSER` and `PGDATABASE`.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          client = config.idr.yugabytedb.clients.${name};
          database = {
            inherit (mesh) id;
            peerModule = mesh.peers.${config.idr.yugabytedb.clients.${name}.meshId}.module;
          };
        };
      }));
      default = {};
      description = ''
        Application services that use the cluster, each as the YSQL role of
        its name. A client removed from the configuration loses its login;
        its role and database stay.
      '';
    };
    backup = {
      schedule = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "daily";
        description = "When, as a systemd calendar event, the standalone node or the node that holds the service's mesh lease `backup` dumps every database into `backups/` of its state directory. No backups when null.";
      };
      keep = mkOption {
        type = types.ints.positive;
        default = 7;
        description = "Dump sets that each node keeps.";
      };
    };
  };

  config = {
    idr.envoy.gateways = lib.mkIf mesh.enable (
      lib.mapAttrs (name: _: {
        ingress = {
          tlsListeners = lib.mkDefault ["postgresql"];
          envoy = {
            meshClusters.${gatewayCluster} = {
              peer = mesh.id;
              port = 5433;
            };
            resources.listeners = [
              {
                name = "postgresql";
                filter_chains = map (certificate: {
                  name = certificate;
                  transport_socket = {
                    name = "envoy.transport_sockets.tls";
                    typed_config = {
                      "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                      common_tls_context = {
                        alpn_protocols = ["postgresql"];
                        tls_certificate_sds_secret_configs = [{name = certificate;}];
                      };
                    };
                  };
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
                }) (lib.attrNames config.idr.envoy.gateways.${name}.ingress.certificates);
              }
            ];
          };
        };
      })
      cfg.gateways
    );

    assertions =
      lib.concatLists (lib.mapAttrsToList (name: entry:
        [
          {
            assertion = config.idr.envoy.gateways ? ${name};
            message = "idr.yugabytedb.gateways.${name} of service ${unit} has no entry in idr.envoy.gateways.";
          }
        ]
        ++ map (line: {
          assertion = hbaRule line != null;
          message = "idr.yugabytedb.gateways.${name}.hba of service ${unit}: `${line}` is not `<database> <user> <method> [options]`.";
        })
        entry.hba)
      cfg.gateways)
      ++ [
        {
          assertion = !mesh.enable || lib.isAttrs mesh.instanceName;
          message = "YugabyteDB service ${unit} needs a generated mesh instance name.";
        }
        {
          assertion = !mesh.enable || (lib.allUnique clientIds && !(lib.elem mesh.id clientIds));
          message = "idr.yugabytedb.clients of ${unit}: each client has a mesh ID of its own, other than the cluster's.";
        }
        {
          assertion = mesh.enable || (cfg.masters == 1 && lib.elem cfg.settings.master.replication_factor [1 "1"]);
          message = "YugabyteDB service ${unit} outside the mesh needs one master and replication factor 1.";
        }
        {
          assertion = mesh.enable || (cfg.clients == {} && cfg.gateways == {});
          message = "YugabyteDB service ${unit} needs the mesh for clients and gateways. Outside the mesh, declare YSQL roles with passwords.";
        }
        {
          assertion = mesh.enable || !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Set idr.network.join of YugabyteDB service ${unit} to a private namespace. The internal listeners accept unauthenticated connections.";
        }
        {
          assertion = mesh.enable || (config.idr.dataDirs.default.path or null) != null;
          message = "Set idr.dataDirs.default.path of standalone YugabyteDB service ${unit} to persistent storage.";
        }
        {
          assertion = !(cfg.clients ? yugabyte || cfg.clients ? postgres || cfg.ysql.roles ? yugabyte || cfg.ysql.roles ? postgres);
          message = "idr.yugabytedb.clients or ysql.roles of ${unit} declares yugabyte or postgres, the cluster's superusers.";
        }
        {
          assertion = !(lib.any newlines (lib.attrValues cfg.settings.master ++ lib.attrValues cfg.settings.tserver));
          message = "idr.yugabytedb.settings of ${unit}: a flag's value has no newline or carriage return.";
        }
        {
          assertion = !(lib.any (flags: flags ? flagfile || flags ? master_join_existing_universe) [cfg.settings.master cfg.settings.tserver]);
          message = "idr.yugabytedb.settings of ${unit}: give the flags themselves rather than a flagfile; a node's start decides master_join_existing_universe.";
        }
        {
          assertion = ysql || (cfg.ysql.roles == {} && cfg.ysql.databases == {} && !backups);
          message = "idr.yugabytedb of ${unit}: ysql and backup need YSQL, which enable_ysql = false turns off.";
        }
        {
          # Otherwise the tablet server puts its YSQL socket in the private
          # /tmp, where the other units do not find it.
          assertion = builtins.stringLength runtime <= 60;
          message = "The service name ${unit} is too long for YugabyteDB's socket directory, ${runtime}: it has at most 40 characters.";
        }
      ]
      ++ lib.mapAttrsToList (database: declared: {
        assertion = declared.owner == "yugabyte" || cfg.ysql.roles ? ${declared.owner};
        message = "idr.yugabytedb.ysql.databases.${database}.owner of ${unit} is ${declared.owner}, which is neither in ysql.roles or clients nor yugabyte.";
      })
      cfg.ysql.databases;

    idr.yugabytedb.masters = lib.mkIf (!mesh.enable) (lib.mkDefault 1);
    idr.yugabytedb.ysql = lib.mkIf ysql {
      roles = lib.mapAttrs (_: _: {}) cfg.clients;
      databases = lib.mkMerge (lib.mapAttrsToList (client: declared: {
          ${declared.database}.owner = lib.mkIf (!(cfg.ysql.roles ? ${declared.database})) (lib.mkDefault client);
        })
        cfg.clients);
    };

    idr.yugabytedb.settings = let
      shared = port:
        {
          # A single named bind address also becomes the private Raft address.
          rpc_bind_addresses = "@host@:${toString port}";
          server_broadcast_addresses = "@host@:${toString port}";
          dns_cache_expiration_ms = lib.mkDefault 5000;
          webserver_interface = address;
          logtostderr = lib.mkDefault true;
          # The workload has no access to the internet.
          callhome_enabled = lib.mkDefault false;
        }
        // lib.optionalAttrs (cfg.location != null) (
          lib.listToAttrs (lib.zipListsWith lib.nameValuePair ["placement_cloud" "placement_region" "placement_zone"] (lib.splitString "." cfg.location))
        );
    in {
      master =
        shared 7100
        // {
          fs_data_dirs = "${state}/master";
          tmp_dir = "${runtime}-master";
          master_addresses = "@masters@";
          replication_factor = lib.mkDefault (lib.min 3 cfg.masters);
        };
      tserver =
        shared 9100
        // {
          fs_data_dirs = "${state}/tserver";
          # Also where the tablet server puts its YSQL socket.
          tmp_dir = runtime;
          tserver_master_addrs = "@masters@";
          pgsql_proxy_bind_address = "[${address}]:5433";
          cql_proxy_bind_address = "[${address}]:9042";
          # The reconciler, backups and the operator's programs log in as
          # yugabyte over the socket, which only the node's user and root
          # reach.
          ysql_trust_local_yugabyte_connections = true;
          # Password roles log in by upstream's line `host all all all
          # scram-sha-256`.
          ysql_enable_auth = lib.mkDefault true;
          # Each client to its database and those that its role owns.
          ysql_hba_conf_csv = lib.mkBefore (
            lib.optionals mesh.enable (
              # People through gateways, by their rules.
              lib.concatLists (lib.mapAttrsToList (name: entry: let
                range = top.idr-lib.meshRange {
                  inherit (mesh) ipv6Prefix;
                  inherit (config.idr.envoy.gateways.${name}) id;
                };
              in
                map (line: let
                  parts = hbaRule line;
                in "host ${lib.elemAt parts 0} ${range} ${lib.elemAt parts 1}")
                entry.hba
                # Nothing else from outside, which upstream's last line, for
                # all addresses, would let in with a password.
                ++ ["host all all ${range} reject"])
              cfg.gateways)
              ++ lib.mapAttrsToList (client: declared: let
                owned = lib.attrNames (lib.filterAttrs (_: database: database.owner == client) cfg.ysql.databases);
              in "host ${lib.concatMapStringsSep "," identifier (lib.unique ([declared.database] ++ owned))} ${identifier client} ${top.idr-lib.meshRange {
                inherit (mesh) ipv6Prefix;
                id = declared.meshId;
              }} trust")
              cfg.clients
            )
            # Over the network, the password that initdb gave yugabyte.
            ++ ["host all yugabyte all reject"]
          );
        };
    };

    configData = {
      "node.json".text = builtins.toJSON ({
          version = 1;
          bin = "${cfg.package}/bin";
          inherit runtime state unit endpoints;
          count = cfg.masters;
          metrics =
            {
              master = 7000;
              tserver = cfg.settings.tserver.webserver_port or 9000;
            }
            // lib.optionalAttrs ysql {ysql = cfg.settings.tserver.pgsql_proxy_webserver_port or 13000;}
            // lib.optionalAttrs ycql {ycql = cfg.settings.tserver.cql_proxy_webserver_port or 12000;};
        }
        // lib.optionalAttrs mesh.enable {
          meshId = mesh.id;
          directory = mesh.sharedDirectory;
          prefix = meshPrefix;
        });
      "master.json".text = builtins.toJSON (daemon settings.master);
      "tserver.json".text = builtins.toJSON (daemon settings.tserver);
      "rules.json".text = builtins.toJSON (daemon rules);
    };

    idr.telemetry = {
      metrics =
        lib.mapAttrs (_: file: {
          format = "prometheus";
          inherit file;
        }) ({yugabytedb = metricsFile;}
          // lib.optionalAttrs collecting {configuration = "${runtime}-reconcile/configuration.prom";}
          // lib.optionalAttrs (collecting && backups) {backup = "${state}/backup.prom";});
      # YSQL logs the rule of a failed login with a RADIUS secret as it is,
      # and with the end of a quoted LDAP password. Quotes can stand anywhere
      # in an option, also in its name, so all after the rule's first `=` goes.
      # YSQL also logs the part of a rule that it cannot read, as of a secret
      # with a blank or a comma, and names an option in other messages, as when
      # the method is missing. A translated message still names pg_hba.conf.
      journal.stages = [
        {
          "stage.replace" = {
            expression = ''(?:Connection matched [^=]*=|pg_hba[.]conf[^=]*=|ldapbindpasswd=|radiussecrets=|RADIUS secret list |not in name=value format: |authentication option name: )(.*)'';
            replace = "redacted";
          };
        }
      ];
      alerts =
        {
          "idr-yugabytedb-${builtins.substring 0 12 (digest unit)}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
            IdrYugabyteDBLeaderlessTablets = {
              expr = "max by (source) (idr_yugabytedb_leaderless_tablets{${own}}) > 0";
              for = "2m";
              annotations.summary = "YugabyteDB {{ $labels.source }} has {{ $value }} tablets without a leader.";
            };
            IdrYugabyteDBUnderReplicated = {
              expr = "max by (source) (idr_yugabytedb_under_replicated_tablets{${own}}) > 0";
              for = "5m";
              annotations.summary = "YugabyteDB {{ $labels.source }} has {{ $value }} tablets with too few replicas.";
            };
            IdrYugabyteDBMetricsStale = {
              expr = ''time() - node_textfile_mtime_seconds{${own},file=~"(.*/)?yugabytedb[.]prom"} > 120 or (up{${own},endpoint="files"} unless on (machine,source) idr_yugabytedb_scrape_success{${own}})'';
              for = "5m";
              annotations.summary = "YugabyteDB metrics for {{ $labels.source }} on {{ $labels.machine }} are missing or stale.";
            };
            IdrYugabyteDBMetricsUnavailable = {
              expr = "idr_yugabytedb_scrape_success{${own}} == 0";
              for = "5m";
              annotations.summary = "YugabyteDB {{ $labels.source }} on {{ $labels.machine }} cannot read {{ $labels.component }} metrics.";
            };
          };
        }
        // lib.optionalAttrs collecting (import ./alerts.nix {inherit lib unit;})
        // lib.optionalAttrs (collecting && backups) (import ../telemetry/scheduled-backup.nix {
          inherit lib unit;
          prefix = "yugabytedb";
          product = "YugabyteDB";
          cluster =
            if mesh.enable
            then meshPrefix
            else null;
        });
    };

    idr.stateDirectories.default = "/var/lib/private/${name}";
    idr.secrets-used = flagSecrets ++ ruleSecrets ++ lib.mapAttrsToList (_: role: role.password) passwordRoles;
    # The tablet server's start restarts the master for its changed secrets.
    idr.secrets-restarts = map (secret: secret.restartTarget) flagSecrets;
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) ruleSecrets);
    idr.secrets-restarts-units.reconcile = lib.mapAttrsToList (_: role: role.password.restartTarget) passwordRoles;

    idr.network.restartOnAddressChange = lib.mkIf mesh.enable (lib.mkDefault true);
    idr.network.units = lib.mkIf (!mesh.enable) helpers;
    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkDefault {generate = true;};
      # The tablet server validates every master name before it binds.
      # Keep the full list so a returning master can take the lead.
      dnsFallback = {
        value = "yb-masters";
        field = "masters";
      };
      rolling.enable = lib.mkDefault true;
      # A group of one or two cannot keep a majority through any restart.
      rolling.restartCheck = lib.mkIf (cfg.masters >= 3 && !lib.elem cfg.settings.master.replication_factor [1 2 "1" "2"]) (lib.mkDefault ["${restartCheck}"]);
      startupCheck = [node "started" files.node];
      units = helpers;
      leases = lib.optional backups "backup";
      peers = lib.mkMerge (
        [
          {
            ${mesh.id}.inbound = {
              master-http = tcp 7000;
              master = tcp 7100;
              tablet = tcp 9100;
            };
          }
        ]
        ++ lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound = {
              ysql = tcp 5433;
              ycql = lib.mkIf client.ycql (tcp 9042);
            };
          };
        })
        cfg.clients
        ++ lib.mapAttrsToList (name: _: {${config.idr.envoy.gateways.${name}.id}.inbound.ysql = tcp 5433;}) cfg.gateways
      );
      healthChecks =
        {
          master = {
            exec = [node "master-ready" endpoints];
            timeoutSeconds = 5;
          };
          # No tablet of the node is still bootstrapping.
          tserver = {
            exec = [node "tserver-ready" endpoints];
            timeoutSeconds = 5;
          };
        }
        // lib.optionalAttrs ysql {
          ysql.tcp = {
            host = "mesh";
            port = 5433;
          };
        }
        // lib.optionalAttrs ycql {
          ycql.tcp = {
            host = "mesh";
            port = 9042;
          };
        };
    };

    process.argv = [node "serve" endpoints files.tserver runtime rulesFlagfile discovery];
    systemd.service = {
      description = "YugabyteDB tablet server of ${unit}";
      wants = lib.optionals (!mesh.enable) (map (helper: "${unit}-${helper}.service") helpers);
      # The flags' files keep their paths: what changes in them restarts the
      # node, as a change of the master's unit does through discovery.
      restartTriggers = [(restartDigest "tserver") (restartDigest "master")];
      reloadTriggers = [reloadDigest];
      serviceConfig =
        common
        // daemonService
        // {
          Type =
            if mesh.enable
            then "notify"
            else "exec";
          # The mesh's monitor reports the startup check.
          NotifyAccess = lib.mkIf mesh.enable "all";
          ExecStartPre = [
            "${node} validate ${files.tserver}"
            writeRules
            "+${systemctl} restart ${discovery}"
          ];
          # A later start can bring up the master before discovery has
          # learned the new mesh address.
          ExecStopPost = [
            "+${systemctl} stop ${discovery}"
            "+${lib.getExe' pkgs.coreutils "rm"} -f ${endpoints} ${rulesFlagfile}"
          ];
          ExecReload = lib.optional mesh.enable "+${node} restore ${files.node}" ++ [writeRules "${node} reload ${endpoints} ${rulesFlagfile}"];
          RuntimeDirectory = [name];
        };
    };

    systemd.services =
      {
        # Root proposes the masters and restarts this node's master, neither of
        # which the tablet server's user may do. The tablet server's start
        # restarts this unit, in the node's rolling turn.
        discover = {
          description = "Masters of ${unit}";
          restartIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Type = "exec";
            ExecStart = "+${node} discover ${files.node} ${endpoints} ${files.master} ${files.tserver} ${runtime}-master ${masterDigest} ${unit}-master.service";
          };
        };
        # Discovery restarts it. A restart propagated from the tablet
        # server's unit would go ahead when the mesh cancels the tablet
        # server's restart for a turn that does not come. Discovery compares
        # only what this module sets in the unit. What other modules add, such
        # as the mesh's workload settings, applies at the next restart, which
        # `systemctl restart <service>-master` on one node after another
        # brings forward. It has no order with the tablet server, whose start
        # must not wait while a master joins the others.
        master = {
          description = "YugabyteDB master of ${unit}";
          unitConfig.StopWhenUnneeded = lib.mkIf (!mesh.enable) true;
          restartIfChanged = false;
          serviceConfig =
            master
            // {
              ExecCondition = "${node} selected ${endpoints}";
            };
        };
        # At the node's start and whenever what it applies changes; a
        # restart of the tablet server leaves it.
        reconcile = {
          description = "YSQL roles and databases and the placement of ${unit}";
          unitConfig.StopWhenUnneeded = lib.mkIf (!mesh.enable) true;
          after = ["${unit}.service"];
          serviceConfig =
            common
            // {
              Type = "notify";
              NotifyAccess = "all";
              RemainAfterExit = true;
              ExecStart = "${node} reconcile ${endpoints} ${plan}${report}";
              SupplementaryGroups = lib.unique (lib.mapAttrsToList (_: role: role.password.group) passwordRoles);
              TimeoutStartSec = "15min";
              Restart = "on-failure";
              RestartSec = 30;
            }
            // lib.optionalAttrs collecting {
              RuntimeDirectory = "${name}-reconcile";
              RuntimeDirectoryPreserve = "restart";
            };
        };
      }
      // lib.optionalAttrs collecting {
        metrics = {
          description = "YugabyteDB metrics of ${unit}";
          unitConfig.StopWhenUnneeded = lib.mkIf (!mesh.enable) true;
          after = ["${unit}.service"];
          serviceConfig = {
            User = "yb-metrics-${builtins.substring 0 16 (digest unit)}";
            RuntimeDirectory = "${name}-metrics";
            ExecStart = "${node} metrics ${endpoints} ${metricsFile}";
          };
        };
      }
      // lib.optionalAttrs backups {
        backup = {
          description = "Backup of the YSQL databases of ${unit}";
          unitConfig.StopWhenUnneeded = lib.mkIf (!mesh.enable) true;
          after = ["${unit}.service"];
          serviceConfig =
            common
            // {
              Type = "oneshot";
              ExecCondition = ["+${node} backup-triggered ${unit}-backup.service" "${node} backup-due ${endpoints}${report}"];
              ExecStart = "${node} backup ${endpoints} ${toString cfg.backup.keep}${report}";
              # The unfinished dumps of a failed run take the database's disk.
              ExecStopPost =
                ["${lib.getExe' pkgs.coreutils "rm"} -rf ${state}/backups/current.partial"]
                ++ lib.optional collecting "-${node} backup-stopped${report}";
              Restart = "no";
            };
        };
      };

    systemd.timers = lib.mkIf backups {
      # Only while the node runs: the backup's unit would bring up the
      # workload's network otherwise.
      backup = {
        wantedBy = ["${unit}.service"];
        partOf = ["${unit}.service"];
        timerConfig = {
          OnCalendar = cfg.backup.schedule;
          Persistent = true;
        };
      };
    };
  };
}
