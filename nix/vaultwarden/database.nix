top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  db = config.idr.vaultwarden.postgresql;
  clients = config.idr.postgresql-client or {};
  unit = config.systemd.unitName;
in {
  _class = "service";
  key = toString ./database.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts one password per role. Move Vaultwarden ${unit} to a second login before retiring the first."
      [db.password or null config.idr.vaultwarden.settings.DATABASE_URL or null])
  ];

  options.idr.vaultwarden.postgresql = mkOption {
    default = null;
    description = ''
      PostgreSQL connection. Null uses `settings.DATABASE_URL`, or SQLite in
      the data directory without it.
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
          description = "Imported IDR PostgreSQL client supplying connection defaults.";
        };
        host = mkOption {
          type = types.nonEmptyStr;
          default = client.host or "localhost";
          defaultText = lib.literalMD "The client's host or localhost.";
          description = "PostgreSQL host name or address.";
        };
        port = mkOption {
          type = types.ints.between 1 65535;
          default = client.port or 5432;
          defaultText = lib.literalMD "The client's writer port or 5432.";
          description = "PostgreSQL writer port.";
        };
        database = mkOption {
          type = types.nonEmptyStr;
          default = client.database or "vaultwarden";
          defaultText = lib.literalMD "The client's database or vaultwarden.";
          description = "Existing database for Vaultwarden.";
        };
        user = mkOption {
          type = types.nonEmptyStr;
          default = client.user or "vaultwarden";
          defaultText = lib.literalMD "The client's user or vaultwarden.";
          description = "Role that owns the schema, which Vaultwarden migrates at startup.";
        };
        password = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "PostgreSQL password. Omit with the IDR client.";
        };
        sslmode = mkOption {
          type = types.enum ["disable" "allow" "prefer" "require" "verify-ca" "verify-full"];
          default =
            if config.client == null
            then "prefer"
            else "disable";
          defaultText = lib.literalMD "disable with an IDR client, otherwise prefer.";
          description = "PostgreSQL TLS mode.";
        };
        sslrootcert = mkOption {
          type = types.nullOr types.path;
          # libpq otherwise looks for ~/.postgresql/root.crt.
          default =
            if lib.elem config.sslmode ["verify-ca" "verify-full"]
            then "/etc/ssl/certs/ca-certificates.crt"
            else null;
          defaultText = lib.literalMD "System trust bundle in verify-ca and verify-full modes, otherwise null.";
          description = "Trusted CA bundle for PostgreSQL.";
        };
      };
    }));
  };

  config = mkIf (db != null) {
    assertions = [
      {
        assertion = db.client == null || clients ? ${db.client};
        message = "Import the PostgreSQL client named in idr.vaultwarden.postgresql.client on ${unit}.";
      }
    ];
    systemd.service.environment =
      {
        DATABASE_URL = lib.replaceStrings ["%"] ["%%"] "postgresql://${lib.escapeURL db.user}@${top.idr-lib.normalizeHost db.host}:${toString db.port}/${lib.escapeURL db.database}?sslmode=${db.sslmode}";
      }
      // lib.optionalAttrs (db.sslrootcert != null) {PGSSLROOTCERT = "${db.sslrootcert}";};
  };
}
