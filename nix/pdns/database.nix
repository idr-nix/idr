{
  top,
  state,
  runtime,
  ...
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkDefault mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  cfg = config.idr.pdns;
  clients = config.idr.postgresql-client or {};
  client = clients.${cfg.postgresqlClient};
  launch = lib.toList cfg.settings.launch;
  sqlite = launch == ["gsqlite3"];
  postgres = launch == ["gpgsql"];
  extra = cfg.settings.gpgsql-extra-connection-parameters or "";
  dialect =
    if sqlite
    then "sqlite3"
    else "pgsql";
  schema = "${cfg.package}/share/doc/pdns/schema.${dialect}.sql";
  sqlClient =
    if sqlite
    then pkgs.sqlite
    else pkgs.postgresql;
  init = pkgs.writers.writeNu "pdns-schema" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [sqlClient])];
  } (builtins.readFile ./schema.nu);
in {
  options.idr.pdns = {
    postgresqlClient = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      description = "Imported PostgreSQL client for the gpgsql backend. Uses its direct writer port.";
    };
    initializeSchema = mkOption {
      type = types.bool;
      default = postgres || sqlite;
      defaultText = lib.literalMD "Enabled for a single `gpgsql` or `gsqlite3` backend.";
      description = "Install the server package's SQL schema in an empty database. Existing tables are never migrated.";
    };
  };
  config = {
    assertions = [
      {
        assertion = cfg.postgresqlClient == null || clients ? ${cfg.postgresqlClient};
        message = "Import the PostgreSQL client named in idr.pdns.postgresqlClient on ${unit}.";
      }
      {
        assertion = !cfg.initializeSchema || postgres || sqlite;
        message = "PowerDNS ${unit} can initialize a single gpgsql or gsqlite3 backend. For other backends use their own schema setup.";
      }
      {
        assertion = !sqlite || (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path to persist the PowerDNS SQLite database on ${unit}.";
      }
      {
        assertion = !(top.idr-lib.isSecret extra) && builtins.match "(.*[[:space:]])?(ssl)?password[[:space:]]*=.*" (toString extra) == null;
        message = "Use gpgsql-password for PowerDNS ${unit}. PowerDNS logs gpgsql-extra-connection-parameters on connection failure.";
      }
    ];
    idr.pdns.settings = lib.mkMerge [
      {
        launch = mkDefault (
          if cfg.postgresqlClient == null
          then "gsqlite3"
          else "gpgsql"
        );
        gsqlite3-database = mkDefault (
          if sqlite
          then "${state}/pdns.sqlite3"
          else null
        );
        gsqlite3-pragma-foreign-keys = mkDefault (
          if sqlite
          then true
          else null
        );
      }
      (mkIf (cfg.postgresqlClient != null && clients ? ${cfg.postgresqlClient}) {
        gpgsql-host = client.host;
        gpgsql-port = client.port;
        gpgsql-user = client.user;
        gpgsql-dbname = client.database;
      })
    ];
    systemd.service.serviceConfig.ExecStartPre = mkIf cfg.initializeSchema (
      lib.mkAfter ["${init} ${runtime}/pdns.conf ${schema}"]
    );
  };
}
