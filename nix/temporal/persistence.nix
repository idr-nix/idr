{
  top,
  file,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.temporal;
  db = cfg.postgresql;
  clients = config.idr.postgresql-client or {};
  unit = config.systemd.unitName;
  passwords = lib.concatMap (store:
    lib.optional (lib.elem (store.sql.pluginName or null) ["postgres12" "postgres12_pgx"])
    (store.sql.password or null)) (lib.attrValues (cfg.settings.persistence.datastores or {}));
  sql = database: {
    pluginName = "postgres12";
    databaseName = database;
    connectAddr = "${top.idr-lib.normalizeHost db.host}:${toString db.port}";
    connectProtocol = "tcp";
    inherit (db) user;
    password = lib.mkIf (db.password != null) db.password;
  };
  schema = pkgs.writers.writeNu "temporal-schema" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.postgresql cfg.package])];
  } (builtins.readFile ./schema.nu);
in {
  imports = [
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts one password per role. Move Temporal ${unit} to a second login before retiring the first." passwords)
  ];

  options.idr.temporal.postgresql = mkOption {
    default = null;
    description = ''
      Connect both stores to PostgreSQL and maintain their schemas.
      Leave unset for native `settings.persistence` and externally managed schemas.
    '';
    type = types.nullOr (types.submodule ({config, ...}: let
      client =
        if config.client == null
        then {}
        else clients.${config.client} or {};
    in {
      options = {
        client = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Imported IDR PostgreSQL client whose role owns both databases.";
        };
        host = mkOption {
          type = types.nonEmptyStr;
          default = client.host or "localhost";
          defaultText = lib.literalMD "The client's host or `localhost`.";
          description = "PostgreSQL host name or unbracketed IP address.";
        };
        port = mkOption {
          type = types.port;
          default = client.port or 5432;
          defaultText = lib.literalMD "The client's direct writer port or `5432`.";
          description = "PostgreSQL port supporting session locks, bypassing transaction pooling.";
        };
        user = mkOption {
          type = types.nonEmptyStr;
          default = client.user or "temporal";
          defaultText = lib.literalMD "The client's role or `temporal`.";
          description = "PostgreSQL role for both Temporal stores.";
        };
        password = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "PostgreSQL password, omitted with the IDR client.";
        };
        database = mkOption {
          type = types.nonEmptyStr;
          default = client.database or "temporal";
          defaultText = lib.literalMD "The client's database or `temporal`.";
          description = "Existing database for workflows and cluster state.";
        };
        visibilityDatabase = mkOption {
          type = types.nonEmptyStr;
          default = "${config.database}_visibility";
          defaultText = lib.literalMD "The workflow database name followed by `_visibility`.";
          description = "Existing database for workflow visibility and search.";
        };
        manageSchema = mkOption {
          type = types.bool;
          default = true;
          description = "Initialize and upgrade both schemas with the server package's temporal-sql-tool before starting.";
        };
      };
    }));
  };
  config = lib.mkIf (db != null) {
    assertions = [
      {
        assertion = db.client == null || clients ? ${db.client};
        message = "Import the PostgreSQL client named in idr.temporal.postgresql.client on ${unit}.";
      }
      {
        assertion = db.database != db.visibilityDatabase;
        message = "Use separate Temporal workflow and visibility databases on ${unit}.";
      }
    ];
    idr.temporal.settings.persistence = {
      defaultStore = "default";
      visibilityStore = "visibility";
      datastores.default.sql = sql db.database;
      datastores.visibility.sql = sql db.visibilityDatabase;
    };
    systemd.service.serviceConfig.ExecStartPre = lib.mkIf db.manageSchema (lib.mkAfter ["${schema} ${file}"]);
  };
}
