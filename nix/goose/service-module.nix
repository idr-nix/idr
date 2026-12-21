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
  clients =
    lib.attrValues (config.idr.postgresql-client or {})
    ++ lib.attrValues (config.idr.yugabytedb-client or {});
  fromClient = cfg.dbString == null;
  secret = top.idr-lib.isSecret cfg.dbString;
  postgres = lib.elem cfg.driver ["postgres" "pgx"];
  hasLock = postgres || cfg.driver == "mysql";
  lockTimeout =
    if cfg.migrationLock
    then cfg.migrationLockTimeoutSeconds
    else 0;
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
      default = "postgres";
      example = "mssql";
      description = "Goose driver name, as in GOOSE_DRIVER.";
    };
    dbString = mkOption {
      type = types.nullOr (types.either types.nonEmptyStr top.idr-lib.types.secret);
      default = null;
      description = ''
        The connection string for the driver (`GOOSE_DBSTRING`). Supply a
        public string or a runtime secret. With `null`, Goose uses one
        imported PostgreSQL or YugabyteDB client.
      '';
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
      description = "How many seconds Goose waits for the initial database connection.";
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
  };

  config = {
    assertions = [
      {
        assertion = !fromClient || (postgres && lib.length clients == 1);
        message = "Set idr.goose.dbString or import exactly one database client (PostgreSQL or YugabyteDB) in ${config.systemd.unitName}.";
      }
      {
        assertion = cfg.password == null || (lib.isString cfg.dbString && builtins.match "([^:/?#]+://)?[^:@/?#]+@.*" cfg.dbString != null);
        message = "idr.goose.password needs a public connection URL or MySQL DSN with a user name.";
      }
      {
        assertion =
          !lib.isString cfg.dbString
          || (
            builtins.match "([^:/?#]+://)?[^/?#@]*:[^/?#@]*@.*" cfg.dbString
            == null
            && builtins.match "(.*[?&;[:space:]])?(password|pwd)[[:space:]]*=.*" (lib.toLower cfg.dbString) == null
          );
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
        "-connect-timeout=${toString cfg.connectTimeoutSeconds}s"
        "-lock-timeout=${toString lockTimeout}"
      ]
      ++ lib.optional (cfg.password != null) "-password"
      ++ lib.optional cfg.allowMissing "-allow-missing";
    systemd.service = {
      # Run with the start jobs. Restarting before multi-user.target can
      # apply a failed non-transactional migration twice in the same switch.
      stopIfChanged = true;
      environment = {
        GOOSE_DRIVER = cfg.driver;
        GOOSE_MIGRATION_DIR = "${migrations}";
        GOOSE_TABLE = escape cfg.migrationsTable;
        GOOSE_DBSTRING = lib.mkIf (!secret) (
          if fromClient
          then "sslmode=disable"
          else escape cfg.dbString
        );
        # Keep the imported libpq environment but bypass transaction pooling.
        PGPORT = lib.mkIf (fromClient && lib.length clients == 1) (toString (lib.head clients).port);
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        LoadCredential =
          lib.optional secret "dbstring:${cfg.dbString.path}"
          ++ lib.optional (cfg.password != null) "password:${cfg.password.path}";
      };
    };
  };
}
