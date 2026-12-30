top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.goose;
  postgresClients =
    lib.attrValues (config.idr.postgresql-client or {})
    ++ lib.attrValues (config.idr.yugabytedb-client or {});
  mariaClients = lib.attrValues (config.idr.mariadb-client or {});
  fromClient = cfg.dbString == null;
  maria =
    if fromClient && postgresClients == [] && lib.length mariaClients == 1
    then lib.head mariaClients
    else null;
  password =
    if maria != null
    then maria.password
    else cfg.password;
  secret = top.idr-lib.isSecret cfg.dbString;
  inlinePassword =
    lib.isString cfg.dbString
    && (
      builtins.match "([^:/?#]+://)?[^/?#@]*:[^/?#@]*@.*" cfg.dbString
      != null
      # MySQL takes the first colon before the last @ preceding the last /.
      # An @ in the database name or query is outside the credentials.
      || (lib.elem cfg.driver ["mysql" "tidb" "starrocks"] && builtins.match "[^:]*:.*@.*/.*" cfg.dbString != null)
      || builtins.match "(.*[?&;[:space:]])?(password|pwd)[[:space:]]*=.*" (lib.toLower cfg.dbString) != null
    );
  postgres = lib.elem cfg.driver ["postgres" "pgx"];
  hasLock = postgres || cfg.driver == "mysql";
  lockTimeout =
    if cfg.migrationLock
    then cfg.migrationLockTimeoutSeconds
    else 0;
  unit = "${config.systemd.unitName}.service";
  # As an ExecCondition, 255 fails the application's start, which its own
  # Restart= then repeats. Other codes skip the start: a stopped migrator is
  # started by the deployment that stopped it, and a failed migration needs a
  # new one.
  check =
    pkgs.writers.writeNu "goose-check" {
      # Nushell complains on every run in a unit without a home directory.
      makeWrapperArgs = ["--set" "XDG_CONFIG_HOME" "/var/empty"];
    } ''
      def main [unit: string] {
        let state = ^${systemdPackage}/bin/systemctl is-active $unit | complete | get stdout | str trim
        exit (match $state { active => 0, inactive | failed => 1, _ => 255 })
      }
    '';
  # Environment= expands systemd specifiers, including in percent-encoded URLs.
  escape = lib.replaceStrings ["%"] ["%%"];

  # Goose expects one directory. Refuse name collisions when assembling it.
  # validate parses the SQL annotations; status also checks version uniqueness.
  collect = pkgs.writers.writeNu "goose-migrations" ''
    def main [out: string, ...dirs: string] {
      mkdir $out
      for dir in $dirs {
        if ($dir | path expand | path type) != "dir" {
          error make --unspanned {msg: $"Expected a migration directory at ($dir)"}
        }
        let files = ls -a $dir | where name ends-with '.sql' | get name
        if ($files | is-not-empty) {
          ^ln -s -t $out ...$files
        }
      }
    }
  '';
  migrations = pkgs.runCommandLocal "goose-migrations" {} ''
    ${collect} "$out" ${lib.escapeShellArgs (map (dir: "${dir}") cfg.migrationsDirs)}
    ${lib.getExe pkgs.goose} -env none -dir "$out" validate
    ${lib.getExe pkgs.goose} -env none -dir "$out" sqlite3 :memory: status
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.telemetry];

  options.idr.goose = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.idr-goose;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.idr-goose";
      description = "The package that runs Goose migrations.";
    };
    driver = mkOption {
      type = types.nonEmptyStr;
      default =
        if maria != null
        then "mysql"
        else "postgres";
      defaultText = lib.literalMD "`mysql` for a connection supplied by a MariaDB client, otherwise `postgres`.";
      example = "mssql";
      description = "Goose driver name, as in GOOSE_DRIVER.";
    };
    dbString = mkOption {
      type = types.nullOr (types.either types.nonEmptyStr top.idr-lib.types.secret);
      default = null;
      description = ''
        The connection string for the driver (`GOOSE_DBSTRING`). Supply a
        public string or a runtime secret. With `null`, Goose uses one
        imported PostgreSQL, YugabyteDB or MariaDB client.
      '';
    };
    database = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default =
        if maria != null && lib.length maria.databases == 1
        then lib.head maria.databases
        else null;
      defaultText = lib.literalMD "The imported MariaDB client's only database, otherwise `null`.";
      description = "Which of the imported MariaDB client's databases to migrate.";
    };
    password = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "The password for the user in the connection URL or MySQL DSN. Goose adds it at runtime.";
    };
    migrationsDirs = mkOption {
      type = types.nonEmptyListOf types.path;
      example = lib.literalExpression ''["''${pkgs.shop}/share/db/migrations" ./migrations]'';
      description = "Directories of Goose SQL migrations. Each version must be unique across all directories.";
    };
    migrationsTable = mkOption {
      type = types.nonEmptyStr;
      default = "goose_db_version";
      description = "The table where Goose records the versions it applies.";
    };
    allowMissing = mkOption {
      type = types.bool;
      default = false;
      description = "Apply pending migrations even if Goose already applied a newer version.";
    };
    connectTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "How many seconds Goose waits for the initial database connection, and for how long it repeats a PostgreSQL or YSQL migration in a transaction that a conflict or a lost connection interrupted. A start that follows a failure waits 10 seconds at most.";
    };
    migrationLock = mkOption {
      type = types.bool;
      default = hasLock;
      defaultText = lib.literalMD "Enabled for the `postgres`, `pgx` and `mysql` drivers.";
      description = "Use a session lock for PostgreSQL or YSQL, or a lock table for MySQL.";
    };
    migrationLockTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "How many seconds Goose waits for the migration lock.";
    };
    check = mkOption {
      type = types.listOf types.str;
      default = ["${check}" unit];
      defaultText = lib.literalMD "a program and the name of this service's unit";
      readOnly = true;
      description = ''
        Command that tells whether this service applied its migrations, for
        the `ExecCondition` or `idr.mesh.rolling.restartCheck` of an
        application. It exits with 0 if so, with 255 while Goose is still
        trying, and with 1 if Goose is stopped, or waits for a deployment
        because a migration failed or Goose was killed.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion =
          !fromClient
          || (postgres && lib.length postgresClients == 1 && mariaClients == [])
          || (cfg.driver == "mysql" && maria != null);
        message = "Set idr.goose.dbString or import exactly one database client matching the driver (PostgreSQL, YugabyteDB or MariaDB) in ${config.systemd.unitName}.";
      }
      {
        assertion =
          if maria != null
          then lib.elem cfg.database maria.databases
          else cfg.database == null;
        message = "Use idr.goose.database only with an imported MariaDB connection. Select one of its declared databases when the client has several.";
      }
      {
        assertion = maria == null || !lib.hasInfix ":" maria.user;
        message = "The MySQL driver cannot represent a colon in the MariaDB login for Goose.";
      }
      {
        assertion = maria == null || maria.onChange == "restart";
        message = "Keep the MariaDB client's onChange = \"restart\" for Goose, which reads credentials at startup.";
      }
      {
        assertion = cfg.password == null || (lib.isString cfg.dbString && builtins.match "([^:/?#]+://)?[^:@/?#]+@.*" cfg.dbString != null);
        message = "idr.goose.password needs a public connection URL or MySQL DSN with a user name.";
      }
      {
        assertion = !inlinePassword;
        message = "Keep passwords out of the Nix store. Set idr.goose.password or give dbString as a secret.";
      }
      {
        assertion = !cfg.migrationLock || hasLock;
        message = "idr.goose.migrationLock requires PostgreSQL or MySQL.";
      }
    ];

    idr.secrets-used = lib.optional secret cfg.dbString ++ lib.optional (cfg.password != null) cfg.password;
    # Only a changed connection string can select another database. A fresh
    # invocation always reads the current password.
    idr.secrets-restarts = lib.optional secret cfg.dbString.restartTarget;
    idr.telemetry.alerts.goose = {
      language = "logql";
      rules.GooseMigrationCost = {
        expr = lib.mkDefault ''
          sum by (machine, source) (count_over_time(
            {source="${config.systemd.unitName}"} |= "goose run" | logfmt
            | elapsed_seconds > 300 or cpu_seconds > 60 or peak_kib > 524288
            | __error__ = "" [10m]
          )) > 0
        '';
        annotations.summary = lib.mkDefault "Goose took over five minutes, a minute of CPU or 512 MiB on {{ $labels.machine }} for {{ $labels.source }}.";
      };
    };
    process.argv =
      [
        (lib.getExe cfg.package)
        "-unit=${unit}"
        "-connect-timeout=${toString cfg.connectTimeoutSeconds}s"
        "-lock-timeout=${toString lockTimeout}"
      ]
      ++ lib.optional (password != null) "-password"
      ++ lib.optional cfg.allowMissing "-allow-missing";
    systemd.service = {
      # Run with the start jobs. Restarting before multi-user.target can
      # apply a failed non-transactional migration twice in the same switch.
      stopIfChanged = true;
      environment = {
        GOOSE_DRIVER = cfg.driver;
        GOOSE_MIGRATION_DIR = "${migrations}";
        GOOSE_TABLE = escape cfg.migrationsTable;
        GOOSE_DBSTRING = lib.mkIf (!secret && !inlinePassword) (
          if !fromClient
          then escape cfg.dbString
          else if maria != null && cfg.database != null
          then
            escape "${maria.user}@tcp(${maria.host}:${toString maria.port})/${lib.escapeURL cfg.database}"
            + lib.optionalString maria.galera "?wsrep_sync_wait=1"
          else "sslmode=disable"
        );
        # Keep the imported libpq environment but bypass transaction pooling.
        PGPORT = lib.mkIf (fromClient && lib.length postgresClients == 1) (toString (lib.head postgresClients).port);
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # As any mesh workload. A migration that failed by itself waits for a
        # deployment, as it can have been applied in part. So can the one in
        # which Goose was killed or, with status 2, crashed.
        Restart = "on-failure";
        RestartPreventExitStatus = "65 2 SIGKILL";
        # Long against the up to ten seconds that a retry waits: the start of
        # multi-user.target, and so a deployment, needs a moment in which no
        # migrator on the machine is starting. A fixed delay can keep several
        # of them taking turns.
        RestartSec = 30;
        RestartRandomizedDelaySec = 30;
        DynamicUser = true;
        LoadCredential =
          lib.optional secret "dbstring:${cfg.dbString.path}"
          ++ lib.optional (password != null) "password:${password.path}";
      };
    };
  };
}
