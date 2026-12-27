top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.documentdb;
  mesh = config.idr.mesh;
  inherit (mesh) id;
  inherit (cfg) backend database port;
  pg = backend == "postgresql";
  unit = config.systemd.unitName;
  runtime = "/run/documentdb-${unit}";
  local =
    if pg
    then config.idr.postgresql.local
    else config.idr.yugabytedb.local;
  sqlRuntime = local.runtime;
  patroniPort =
    if pg
    then config.idr.postgresql.patroni.apiPort
    else null;
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  secret = top.idr-lib.types.secret;
  login =
    if pg
    then "postgres"
    else "yugabyte";
  loginOptions = {
    password = mkOption {
      type = secret;
      description = "SCRAM password of the client.";
    };
    access = mkOption {
      type = types.enum ["readAnyDatabase" "readWriteAnyDatabase" "clusterAdmin"];
      description = "Explicit cluster-wide grant. clusterAdmin includes writes and administrative access.";
    };
  };
  logins = cfg.users // cfg.clients;
  roles = lib.mapAttrs (_: client: {inherit (client) password;}) logins;
  localRoles = ["documentdb_bg_worker_role"] ++ lib.attrNames logins;
  accessRoles =
    {
      readAnyDatabase = "documentdb_readonly_role";
      clusterAdmin = "documentdb_admin_role";
    }
    // lib.optionalAttrs pg {readWriteAnyDatabase = "documentdb_rbac_readwrite_anydb_role";};
  grants = lib.concatStrings (lib.mapAttrsToList (name: client: let
    # Repeating even an unchanged grant invalidates YSQL's catalog caches.
    change = access: role: let
      grant = access == client.access;
      command =
        if grant
        then "GRANT ${role} TO"
        else "REVOKE ${role} FROM";
    in ''
      SELECT '${command} "${name}"' WHERE ${lib.optionalString grant "NOT "}EXISTS (
        SELECT FROM pg_auth_members WHERE roleid = '${role}'::regrole AND member = '"${name}"'::regrole
      )\gexec
    '';
  in
    lib.concatStrings (lib.mapAttrsToList change accessRoles))
  logins);
  # CREATE EXTENSION keeps the version that a database has. After a failover or
  # a rollback, the primary can run older libraries than the catalogs, and
  # there is no update to an older version.
  updates = ''
    BEGIN;
    SELECT format('ALTER EXTENSION %I UPDATE', name)
    FROM unnest(ARRAY['documentdb_core', 'documentdb', 'documentdb_extended_rum']) WITH ORDINALITY AS extensions (name, place)
    JOIN pg_available_extensions USING (name)
    WHERE regexp_split_to_array(installed_version, '[-.]')::int[] < regexp_split_to_array(default_version, '[-.]')::int[]
    ORDER BY place
    \gexec
    COMMIT;
  '';
  cert = mesh.tls.certificates.documentdb;
  schema = pkgs.writeText "documentdb-schema.sql" ("CREATE EXTENSION IF NOT EXISTS documentdb CASCADE;\n" + grants);
  # Concurrent catalog writes invalidate the long transaction installing
  # DocumentDB. Run it after the YSQL reconciler, on one ready node.
  ysqlSocket = ''ls --all $runtime | get name | where {|p| ($p | path basename | str starts-with ".yb.") and ($p | path join .s.PGSQL.5433 | path exists) } | first'';
  install = pkgs.writers.writeNu "documentdb-schema" ''
    def main [runtime: path, sql: path, client: path, database: string, ...check: string] {
      let lease = open /run/idr-mesh/leases/documentdb.json
      if $lease.version != 1 or not $lease.held or $lease.until <= ((date now | into int) // 1000000000) { return }
      let socket = ${ysqlSocket}
      run-external ...$check
      exec $client -X -q --host $socket -p 5433 -U yugabyte -d $database -v ON_ERROR_STOP=1 -f $sql
    }
  '';
  gateway = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "documentdb-${unit}";
    settings = cfg.gateway.settings;
  };
  run = pkgs.writers.writeNu "documentdb-start" ''
    def main [path: path, runtime: path, program: path] {
      let settings = open $path
      let ysql = $settings.PostgresSystemUser == "yugabyte"
      let endpoint = if $ysql { ${ysqlSocket} } else { $runtime }
      $settings | upsert PostgresHostName $endpoint | to json | save --force $path
      if $ysql {
        exec $program $path
      } else {
        exec $program run --config $path
      }
    }
  '';
in {
  _class = "service";
  imports = [
    (lib.modules.importApply ./gateways.nix top)
  ];
  key = toString ./service-module.nix;
  options.idr.documentdb = {
    backend = mkOption {
      type = types.enum ["postgresql" "yugabytedb"];
      description = "The SQL service that hosts the extension.";
    };
    allowPreview = lib.mkEnableOption "the YugabyteDB DocumentDB preview";
    database = mkOption {
      type = types.str;
      default = login;
      defaultText = lib.literalMD "`postgres` for PostgreSQL or `yugabyte` for YugabyteDB";
      description = "SQL database containing the DocumentDB catalogs.";
    };
    port = mkOption {
      type = types.port;
      default = 10260;
      description = "Gateway TCP port on the mesh.";
    };
    gateway = {
      package = mkOption {
        type = types.package;
        default =
          if pg
          then top.self.packages.${system}.documentdb-gateway
          else top.self.packages.${system}.yugabyte-documentdb-gateway;
        defaultText = lib.literalMD "the gateway matching the backend";
        description = "Gateway executable for the installed extension version.";
      };
      settings = mkOption {
        type = types.attrsOf json;
        default = {};
        description = "Upstream SetupConfiguration.json with runtime credentials.";
      };
    };
    users = mkOption {
      type = types.attrsOf (types.submodule {options = loginOptions;});
      default = {};
      description = "Personal database logins without a mesh peer.";
    };
    clients = mkOption {
      default = {};
      description = "Mesh clients. Each access level spans all logical databases.";
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options =
          loginOptions
          // {
            meshId = mkOption {
              type = types.strMatching "[0-9a-f]{12}";
              description = "Application mesh service ID.";
            };
            psk = mkOption {
              type = secret;
              description = "Client mesh PSK.";
            };
            database = mkOption {
              type = types.str;
              default = name;
              description = "Logical database for the client.";
            };
            module = mkOption {
              type = types.deferredModule;
              readOnly = true;
              description = "Import into the client workload for gateway connectivity.";
            };
          };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name id backend port patroniPort;
          client = config;
          peer = mesh.peers.${config.meshId}.module;
        };
      }));
    };
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion =
            lib.intersectAttrs logins (
              if pg
              then config.idr.postgresql.clients
              else config.idr.yugabytedb.clients
            )
            == {};
          message = "Use separate SQL and DocumentDB client logins so mesh SQL access cannot inherit a DocumentDB grant.";
        }
        {
          assertion = lib.intersectAttrs cfg.users cfg.clients == {};
          message = "DocumentDB clients and personal logins must have different names.";
        }
        {
          assertion = builtins.match "[a-zA-Z0-9_-]{1,63}" database != null;
          message = "Choose a simple SQL database name for the DocumentDB gateway and its worker connections.";
        }

        {
          assertion =
            if pg
            then options ? idr.postgresql
            else options ? idr.yugabytedb && cfg.allowPreview;
          message = "DocumentDB requires its selected SQL service and explicit allowPreview for YugabyteDB.";
        }
        {
          assertion = mesh.tls.caSecret != null;
          message = "DocumentDB requires idr.mesh.tls.caSecret for gateway TLS.";
        }
        {
          assertion = lib.all (name: builtins.match "[a-zA-Z][a-zA-Z0-9_-]{0,62}" name != null && !lib.any (prefix: lib.hasPrefix prefix (lib.toLower name)) cfg.gateway.settings.BlockedRolePrefixes) (lib.attrNames logins);
          message = "Use distinct non-system SQL logins for DocumentDB clients.";
        }
        {
          assertion = pg || lib.all (c: c.access != "readWriteAnyDatabase") (lib.attrValues logins);
          message = "YugabyteDB preview write access requires an explicit clusterAdmin grant.";
        }
      ];
      idr.documentdb.gateway.settings = {
        PostgresSystemUser = login;
        PostgresDataUser = login;
        PostgresDatabase = database;
        PostgresPort =
          if pg
          then config.idr.postgresql.port
          else 5433;
        NodeHostName = "${id}.mesh";
        GatewayListenPort = port;
        BlockedRolePrefixes = ["documentdb" "citus" "pg" "internal_role" "postgres" "yugabyte"];
        UseLocalHost = false;
        EnableV2Runtime = lib.mkIf pg true;
        CertificateOptions = {
          CertType = "PemFile";
          FilePath = cert.cert;
          # FilePath loads only the leaf. CaPath also reads the chain during CA rotation.
          CaPath = lib.mkDefault cert.cert;
          KeyFilePath = cert.key;
        };
      };
      idr.mesh = {
        units = ["documentdb"];
        tls = {
          certificates.documentdb.names = ["${id}.mesh" "*.${id}.mesh"];
          onRenew = lib.mkDefault "none";
        };
        peers = lib.mkMerge (lib.mapAttrsToList (_: c: {
            ${c.meshId} = {
              inherit (c) psk;
              inbound = {
                documentdb = {
                  proto = "tcp";
                  inherit port;
                };
                patroni = lib.mkIf pg {
                  proto = "tcp";
                  port = patroniPort;
                };
              };
            };
          })
          cfg.clients);
      };
      idr.secrets-used = gateway.secrets;
      idr.secrets-restarts-units.documentdb = gateway.restartTargets;
      systemd.services.documentdb = {
        description = "DocumentDB gateway of ${unit}";
        # A restarted tablet server can use a different socket after a mesh address change.
        partOf = lib.optional (!pg) "${unit}.service";
        after = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          User = local.user;
          RuntimeDirectory = "documentdb-${unit}";
          RuntimeDirectoryMode = "0700";
          LoadCredential = gateway.credentials;
          ExecStartPre = gateway.render "${runtime}/gateway.json";
          ExecStart = "${run} ${runtime}/gateway.json ${sqlRuntime} ${lib.getExe' cfg.gateway.package "documentdb-gateway"}";
          Restart = "always";
          RestartSec = 5;
        };
      };
    }
    (lib.optionalAttrs (options ? idr.postgresql) (lib.mkIf pg {
      systemd.service.restartTriggers = [(builtins.toJSON (lib.getAttrs ["cron.log_run" "cron.use_background_workers"] config.idr.postgresql.patroni.settings.postgresql.parameters))];
      idr.postgresql = {
        package = lib.mkOverride 1100 pkgs.postgresql_18;
        extraPlugins = server: let
          major = lib.versions.major server.version;
          extension = top.self.packages.${system}."postgresql-${major}-documentdb" or (throw "No DocumentDB package for PostgreSQL ${major} on ${system}.");
        in [server.pkgs.pg_cron server.pkgs.pgvector server.pkgs.postgis extension];
        settings = {
          shared_preload_libraries = ["pg_cron" "pg_documentdb_core" "pg_documentdb" "pg_documentdb_extended_rum"];
          "cron.database_name" = database;
          "documentdb.bg_worker_database_name" = database;
          "documentdb.alternate_index_handler_name" = "extended_rum";
          "documentdb.enable_readwrite_any_database_role_enforcement" = true;
        };
        patroni.settings.postgresql = {
          # The primary publishes the dynamic settings to all replicas.
          # Unix sockets belong to individual members, even on one host.
          parameters = {
            # pg_cron stores the creating primary's socket in each job.
            # Run locally after promotion, including for existing jobs.
            "cron.use_background_workers" = true;
            # Two index jobs run every two seconds, and nothing purges the
            # table of runs. Failed runs are in PostgreSQL's log.
            "cron.log_run" = lib.mkDefault false;
            "documentdb.localhost_connection_string" = "host=${sqlRuntime}";
          };
          pg_hba = map (role: ''local "${database}" "${role}" peer map=idr'') localRoles;
          pg_ident = map (role: "idr ${local.user} ${role}") localRoles;
        };
        inherit roles;
        databases.${database} = {
          owner = login;
          extensions = lib.mkBefore ["documentdb_core" "pg_cron" "tsm_system_rows" "vector" "postgis" "documentdb" "documentdb_extended_rum"];
          # The extension looks up its types even for pg_is_in_recovery(),
          # which Patroni's rewind user runs against postgres after promotion.
          sql = lib.mkBefore (updates
            + lib.optionalString (database == "postgres") ''
              GRANT USAGE ON SCHEMA documentdb_core, documentdb_api_internal TO rewind;
            ''
            # Upstream grants it to the other access roles. Without it, a query
            # of a collection with an index is refused.
            + "GRANT USAGE ON SCHEMA documentdb_extended_rum_catalog TO ${accessRoles.readWriteAnyDatabase};\n"
            + grants);
        };
      };
    }))
    (lib.optionalAttrs (options ? idr.yugabytedb) (lib.mkIf (!pg) {
      idr.mesh.declarations.documentdb = {
        file = schema;
        lease = "documentdb";
      };
      idr.mesh.units = ["documentdb-schema"];
      systemd.services.documentdb-schema = {
        description = "Apply the DocumentDB schema on one YugabyteDB node";
        after = ["${unit}-reconcile.service"];
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          User = local.user;
          Restart = "no";
          TimeoutStartSec = "15min";
          ExecStart = lib.escapeShellArgs ([install sqlRuntime schema (lib.getExe' config.idr.yugabytedb.package "ysqlsh") database] ++ mesh.declarations.documentdb.check);
        };
      };
      systemd.timers.documentdb-schema = {
        wantedBy = ["${unit}.service"];
        partOf = ["${unit}.service"];
        timerConfig = {
          OnActiveSec = "5s";
          OnUnitInactiveSec = "30s";
          AccuracySec = "2s";
        };
      };
      idr.yugabytedb = {
        settings = lib.genAttrs ["master" "tserver"] (kind: {
          allowed_preview_flags_csv = "ysql_enable_documentdb";
          ysql_enable_documentdb = true;
          enable_pg_cron = true;
          ysql_cron_database_name = database;
          ysql_pg_conf_csv = lib.mkIf (kind == "tserver") ["cron.log_run=off"];
          # The gateway uses the private socket. The extension opens
          # connections back to YSQL on the node's own mesh address.
          ysql_hba_conf_csv = lib.mkIf (kind == "tserver") (lib.concatMap (role: [
              ''local "${database}" "${role}" trust''
              ''host "${database}" "${role}" samehost trust''
            ])
            localRoles);
        });
        ysql = {
          inherit roles;
          databases.${database} = {
            owner = login;
          };
        };
      };
    }))
  ];
}
