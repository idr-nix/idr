top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  unit = config.systemd.unitName;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.goalert;
  inherit (cfg) admin credentials port;
  server = lib.getExe cfg.package;
  runtime = "goalert-${unit}";
  startupSeconds = 300;
  flags = lib.filterAttrs (_: value: value != null) cfg.flags;
  clients = config.idr.postgresql-client or {};
  db = cfg.postgresql;
  database = "postgresql://${lib.escapeURL db.user}@${top.idr-lib.normalizeHost db.host}:${toString db.port}/${lib.escapeURL db.database}?sslmode=${db.sslmode}";
  url = builtins.match "(https?)://([a-zA-Z0-9.-]+|[[][0-9A-Fa-f:.]+[]])(:([0-9]{1,5}))?(/[-A-Za-z0-9._~/]*)?" cfg.publicUrl;
  part = i: let
    value =
      if url == null
      then null
      else lib.elemAt url i;
  in
    if value == null
    then ""
    else value;
  health = "${cfg.origin.path}/health";
  allowed = name: value:
    builtins.match "[a-z][a-z0-9-]*" name
    != null
    && !lib.elem name ["listen" "public-url" "http-prefix" "data-encryption-key" "data-encryption-key-old" "help" "list-experimental"]
    && (
      if lib.elem name ["db-url" "db-url-next"] || builtins.match ".*-key-(data|file)" name != null
      then isSecret value
      else true
    );
  listen = lib.attrValues (lib.filterAttrs (name: value:
    value != "" && lib.elem name ["listen-prometheus" "listen-pprof" "listen-tls" "listen-sysapi" "smtp-listen" "smtp-listen-tls" "status-addr"])
  flags);
  listenerPort = address: let
    parts =
      if lib.isString address
      then builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" address
      else null;
  in
    if parts == null
    then 0
    else lib.toIntBase10 (lib.last parts);
  ports = [port] ++ map listenerPort listen ++ lib.optional (cfg.alertmanagers != {}) cfg.alertmanagerPort;
  encryptedFlags = lib.filterAttrs (_: isSecret) flags;
  secrets = lib.mapAttrs' (key: lib.nameValuePair "GOALERT_${lib.toUpper (lib.replaceStrings ["-"] ["_"] key)}") encryptedFlags // credentials;
  render = value:
    if lib.isBool value
    then lib.boolToString value
    else if lib.isList value
    then lib.concatStringsSep "," value
    else toString value;
  args =
    lib.mapAttrsToList (key: value: "--${key}=${render value}") (removeAttrs flags (lib.attrNames encryptedFlags))
    ++ ["--listen=[::]:${toString port}" "--public-url=${cfg.publicUrl}"];
  plan = pkgs.writeTextFile {
    name = "goalert.json";
    text = builtins.toJSON {
      inherit args;
      credentials = lib.attrNames secrets;
      admin =
        lib.mapNullable (a: lib.escapeShellArgs [server "add-user" "--admin" "--user=${a.user}" "--email=${a.email}"])
        admin;
    };
    # Parse the actual flags without starting listeners or accessing PostgreSQL.
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${server} --list-experimental ${lib.escapeShellArgs (args ++ map (key: "--${key}=placeholder") (lib.attrNames encryptedFlags))} > /dev/null
    '';
  };
  start = pkgs.writers.writeNu "goalert-start" {
    makeWrapperArgs = lib.optionals (admin != null) [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [pkgs.postgresql pkgs.util-linux])
      "--set"
      "SHELL"
      pkgs.runtimeShell
    ];
  } (builtins.readFile ./start.nu);
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./auth.nix top)
    (lib.modules.importApply ./settings.nix top)
    (lib.modules.importApply ./provision.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "GoAlert ${unit} keeps encrypted settings and keys. Stage the replacement using dataEncryptionKeyOld and re-encrypt the data before retiring the previous key." [cfg.dataEncryptionKey cfg.dataEncryptionKeyOld])
    (top.idr-lib.blockSecretRotation "GoAlert ${unit} uses its initial administrator password only when creating the first account. Change it in GoAlert." [admin.password or null])
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts one password per role. Move GoAlert ${unit} to a second login before retiring the first." [db.password or null flags.db-url or null flags.db-url-next or null])
  ];

  options.idr.goalert = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.goalert;
      defaultText = lib.literalMD "The IDR GoAlert package with its embedded UI.";
      description = "GoAlert server package.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8081;
      description = "HTTP port in the service's private network namespace.";
    };
    publicUrl = mkOption {
      type = types.nonEmptyStr;
      description = "External HTTP or HTTPS URL, including any path prefix, for links and callbacks.";
    };
    origin = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      readOnly = true;
      description = "Public scheme, authority and path shared by the server and gateways.";
    };
    dataEncryptionKey = mkOption {
      type = top.idr-lib.types.secret;
      description = "Key for sensitive settings and signing keys in PostgreSQL. Keep it with backups of the database.";
    };
    dataEncryptionKeyOld = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "Fallback decryption key during a staged key change.";
    };
    postgresql = mkOption {
      default = null;
      description = "Database connection. Omit only when supplying a native flags.db-url secret.";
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
            defaultText = lib.literalMD "The client's direct writer port or 5432.";
            description = "PostgreSQL writer port with session locks.";
          };
          database = mkOption {
            type = types.nonEmptyStr;
            default = client.database or "goalert";
            defaultText = lib.literalMD "The client's database or goalert.";
            description = "Existing database for GoAlert.";
          };
          user = mkOption {
            type = types.nonEmptyStr;
            default = client.user or "goalert";
            defaultText = lib.literalMD "The client's user or goalert.";
            description = "Role that owns the database schema.";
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
            # libpq otherwise looks for ~/.postgresql/root.crt in the empty runtime directory.
            default =
              if lib.elem config.sslmode ["verify-ca" "verify-full"]
              then "/etc/ssl/certs/ca-certificates.crt"
              else null;
            defaultText = lib.literalMD "System trust bundle in verify-ca and verify-full modes, otherwise null.";
            description = "Trusted CA bundle for PostgreSQL, shared by GoAlert and the administrator bootstrap.";
          };
        };
      }));
    };
    admin = mkOption {
      default = null;
      description = "Create the first local administrator in a new installation. Existing users and passwords are left alone.";
      type = types.nullOr (types.submodule {
        options = {
          user = mkOption {
            type = types.strMatching "[a-z0-9_.-]{3,24}";
            default = "admin";
            description = "Initial basic login.";
          };
          email = mkOption {
            type = types.nonEmptyStr;
            description = "Initial administrator's email address.";
          };
          password = mkOption {
            type = top.idr-lib.types.secret;
            description = "First-login password, at least 8 characters and at most 72 bytes.";
          };
        };
      });
    };
    flags = mkOption {
      type = types.lazyAttrsOf (types.nullOr (types.oneOf [types.str types.bool types.int (types.listOf types.str) top.idr-lib.types.settingsSecret]));
      default = {};
      description = ''
        Native server flags without the leading dashes. The server receives
        secrets as runtime environment variables, or file paths for file
        options. Set the main listener port, public URL and data keys above.
      '';
    };
    databaseEnvironment = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      readOnly = true;
      description = "Non-secret server and settings writer database connection parameters.";
    };
    credentials = mkOption {
      type = types.raw;
      internal = true;
      readOnly = true;
      description = "Database and data-key credentials shared with the settings writer.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give GoAlert ${unit} a private network namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = url != null && (part 3 == "" || (types.ints.between 1 65535).check (lib.toIntBase10 (part 3)));
        message = "Set idr.goalert.publicUrl on ${unit} to an HTTP or HTTPS origin and optional path prefix.";
      }
      {
        assertion = (db != null) != (flags ? db-url) && (db == null || db.client == null || clients ? ${db.client});
        message = "Set either idr.goalert.postgresql or flags.db-url on ${unit}, and import any named PostgreSQL client.";
      }
      {
        assertion = admin == null || (db != null && (flags.api-only or false) == false);
        message = "Bootstrap the first GoAlert administrator on an engine with idr.goalert.postgresql.";
      }
      {
        assertion = lib.all (key: allowed key flags.${key}) (lib.attrNames flags);
        message = "Use native GoAlert flag names on ${unit}, secret references for database URLs and private keys, and the dedicated listener, public URL and encryption options.";
      }
      {
        assertion = lib.all (p: p > 0 && p <= 65535) ports && lib.allUnique ports;
        message = "Choose distinct TCP ports for GoAlert's listeners on ${unit}.";
      }
    ];

    idr.goalert = {
      origin = {
        scheme = part 0;
        authority = part 1 + part 2;
        path = lib.removeSuffix "/" (part 4);
      };
      databaseEnvironment =
        lib.optionalAttrs (db != null) {
          GOALERT_DB_URL = lib.replaceStrings ["%"] ["%%"] database;
        }
        // lib.optionalAttrs ((db.sslrootcert or null) != null) {
          PGSSLROOTCERT = "${db.sslrootcert}";
        };
      credentials =
        {
          GOALERT_DATA_ENCRYPTION_KEY = cfg.dataEncryptionKey;
        }
        // lib.optionalAttrs (isSecret (flags.db-url or null)) {GOALERT_DB_URL = flags.db-url;}
        // lib.optionalAttrs ((db.password or null) != null) {PGPASSWORD = db.password;}
        // lib.optionalAttrs (cfg.dataEncryptionKeyOld != null) {GOALERT_DATA_ENCRYPTION_KEY_OLD = cfg.dataEncryptionKeyOld;};
    };
    idr.secrets-used = lib.attrValues secrets ++ lib.optional (admin != null) admin.password;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) (lib.attrValues secrets));
    # Election starts the readiness clock before the owner can migrate PostgreSQL.
    idr.mesh.singleton.healthTimeoutSeconds = mkIf mesh.singleton.enable (lib.mkDefault startupSeconds);
    idr.mesh.healthChecks.ready = mkIf mesh.enable {
      http = {
        inherit port;
        host = "::1";
        path = health;
      };
    };
    process.argv = [(toString start) server (toString plan)];
    systemd.service = {
      description = "GoAlert ${unit}";
      wants = lib.optional (admin != null) admin.password.restartTarget;
      after = lib.optional (admin != null) admin.password.restartTarget;
      environment = cfg.databaseEnvironment // {HOME = "/run/${runtime}";};
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = "/run/${runtime}";
        LoadCredential = lib.mapAttrsToList (key: value: "${key}:${value.path}") secrets ++ lib.optional (admin != null) "initial:${admin.password.path}";
        ExecStartPost = [
          (top.idr-lib.waitForHttp pkgs unit "http://[::1]:${toString port}${health}")
        ];
        AmbientCapabilities = lib.optional (lib.any (p: p < 1024) ports) "CAP_NET_BIND_SERVICE";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        # GoAlert only installs its graceful shutdown handler for SIGINT.
        KillSignal = "SIGINT";
        TimeoutStartSec = lib.mkDefault startupSeconds;
        TimeoutStopSec = 130;
        RestartSec = 5;
      };
    };
  };
}
