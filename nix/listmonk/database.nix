top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.listmonk;
  inherit (cfg) admin;
  db = cfg.config.db;
  clients = config.idr.postgresql-client or {};
  client =
    if cfg.postgresqlClient == null
    then {}
    else clients.${cfg.postgresqlClient} or {};
  unit = config.systemd.unitName;
  instance = "listmonk-${unit}";
  local = lib.elem (cfg.settings."upload.provider" or null) [null "filesystem"];
  uploads = lib.defaultTo "uploads" (cfg.settings."upload.filesystem.upload_path" or null);
  schema = pkgs.writers.writeNu "listmonk-schema" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.postgresql cfg.package])];
  } (builtins.readFile ./postgres.nu + builtins.readFile ./schema.nu);
  bootstrap = cfg.manageSchema && admin != null;
  args = config.systemd.lib.escapeSystemdExecArgs;
in {
  _class = "service";
  key = toString ./database.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "listmonk ${unit} reads its initial administrator password only on installation. Change it in listmonk." [admin.password or null])
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts one password per role. Move listmonk ${unit} to another login before retiring the first." [db.password or null])
  ];

  options.idr.listmonk = {
    postgresqlClient = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      description = "Imported PostgreSQL client supplying config.db defaults. Uses the direct writer port for session locks.";
    };
    manageSchema = mkOption {
      type = types.bool;
      default = true;
      description = "Initialize an empty PostgreSQL database and apply listmonk migrations on startup. Disable to supply an existing schema upgraded by the operator.";
    };
    admin = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          username = mkOption {
            type =
              types.addCheck types.nonEmptyStr (user:
                user == lib.trim user && lib.stringLength user >= 3 && lib.stringLength user <= 2000);
            default = "admin";
            description = "Name of the initial listmonk administrator.";
          };
          password = mkOption {
            type = top.idr-lib.types.secret;
            description = "Initial password of 8 to 72 bytes. Existing accounts are left unchanged.";
          };
        };
      });
      default = null;
      description = "Bootstrap the first administrator when installing an empty database. Omit for an existing installation.";
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = mkIf local "/var/lib/private/${instance}";
    })
    {
      assertions = [
        {
          assertion = cfg.postgresqlClient == null || clients ? ${cfg.postgresqlClient};
          message = "Import the PostgreSQL client named in idr.listmonk.postgresqlClient on ${unit}.";
        }
        {
          assertion = db ? password -> top.idr-lib.isSecret db.password;
          message = "Use a secret for idr.listmonk.config.db.password on ${unit}.";
        }
        {
          assertion = !(db ? params) || (lib.isString db.params && builtins.match ".*password[[:space:]]*=.*" (lib.toLower db.params) == null);
          message = "Use config.db.password for listmonk ${unit}. Keep db.params free of secrets.";
        }
        {
          assertion = !local || (config.idr.dataDirs.default.path or null) != null;
          message = "Give listmonk ${unit} an idr.dataDirs.default.path for filesystem uploads. Share the files between singleton candidates.";
        }
      ];
      idr.listmonk.config.db = {
        host = mkDefault (client.host or "localhost");
        port = mkDefault (client.port or 5432);
        user = mkDefault (client.user or "listmonk");
        database = mkDefault (client.database or "listmonk");
        ssl_mode = mkDefault "disable";
        max_open = mkDefault 25;
        max_idle = mkDefault 25;
        max_lifetime = mkDefault "300s";
      };
      idr.secrets-used = lib.optional bootstrap admin.password;
      systemd.service = {
        wants = lib.optional bootstrap admin.password.restartTarget;
        after = lib.optional bootstrap admin.password.restartTarget;
        serviceConfig = {
          StateDirectory = mkIf local instance;
          StateDirectoryMode = mkIf local "0700";
          WorkingDirectory = mkIf local "/var/lib/${instance}";
          LoadCredential = lib.optional bootstrap "initial-admin:${admin.password.path}";
          ExecStartPre = lib.mkAfter (
            [
              (args ([schema "/run/${instance}/config.toml" (lib.getVersion cfg.package) (lib.boolToString cfg.manageSchema)] ++ lib.optional bootstrap admin.username))
            ]
            ++ lib.optional local (args [(lib.getExe' pkgs.coreutils "mkdir") "-p" "--" uploads])
          );
        };
      };
    }
  ];
}
