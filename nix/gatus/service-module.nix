top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.gatus;
  inherit (cfg) settings postgresql;
  inherit (settings.web) address port;
  localHost =
    if address == "[::]"
    then "::1"
    else if lib.elem address ["0.0.0.0" "localhost"]
    then "127.0.0.1"
    else lib.removePrefix "[" (lib.removeSuffix "]" address);
  clients = config.idr.postgresql-client or {};
  unit = config.systemd.unitName;
  instance = "gatus-${unit}";
  storage = settings.storage or {};
  kind =
    if postgresql != null
    then "postgres"
    else storage.type or "memory";
  sqlite = kind == "sqlite";
  # History keys and tables must match the chosen server, including overrides.
  guard = lib.getExe (top.self.packages.${system}.idr-gatus-guard.override {gatus = cfg.package;});
  configure = pkgs.writers.writeNu "gatus-configure" (builtins.readFile ./configure.nu);
  rendered = {
    settings =
      settings
      // lib.optionalAttrs (postgresql != null) {storage = storage // {type = "postgres";};}
      // lib.optionalAttrs sqlite {storage = {path = "gatus.db";} // storage;};
    postgresql =
      if postgresql == null
      then null
      else {
        inherit (postgresql) user port database password sslmode;
        host = top.idr-lib.normalizeHost postgresql.host;
      };
  };
  secrets =
    (top.idr-lib.secretSettings {
      inherit pkgs;
      name = instance;
      settings = rendered;
    }).secrets;

  sensitive = key: lib.elem key ["password" "password-bcrypt-base64" "private-key" "private-key-file" "token" "client-secret" "secret-access-key" "api-key" "api-secret" "access-token" "auth-token"];
  protected = value:
    if isSecret value
    then true
    else if lib.isList value
    then lib.all protected value
    else if lib.isAttrs value && !(value ? outPath)
    then
      lib.all (key:
        if sensitive key
        then value.${key} == null || isSecret value.${key}
        else protected value.${key}) (lib.attrNames value)
    else true;
  template = pkgs.writeTextFile {
    name = "gatus.json";
    text = builtins.toJSON (top.idr-lib.mapSettingsSecrets (secret: {"@idr-secret@" = secret.path;}) rendered);
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${lib.getExe' pkgs.openssl "openssl"} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
        -nodes -subj /CN=gatus.test -keyout check.key -out check.crt
      ${configure} validate "$target" ${guard}
    '';
  };
  deploy = action: "${configure} ${action} ${config.configData."gatus.json".path} ${guard}";
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Gatus ${unit} accepts a single password for Basic authentication or token per external endpoint. Coordinate the change with the callers."
      ([(settings.security.basic.password-bcrypt-base64 or null)] ++ map (ep: ep.token or null) (lib.toList (settings.external-endpoints or []))))
    (top.idr-lib.blockSecretRotation "A PostgreSQL role has one password. Give Gatus ${unit} a second login before retiring the first."
      (lib.optional (top.idr-lib.rotatingPassword (postgresql.password or null)) postgresql.password))
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./telemetry.nix localHost)
    ({options, ...}: {
      config = lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories.default = mkIf sqlite "/var/lib/private/${instance}";
      };
    })
  ];

  options.idr.gatus = {
    package = lib.mkPackageOption pkgs "gatus" {};
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        Gatus configuration as YAML attributes. Endpoint lists concatenate.
        Secrets supply paths for TLS files and their literal value elsewhere.
        Dollar signs are literal. SQLite defaults to gatus.db in the service
        data directory. The web listener defaults to [::]:8080.
      '';
    };
    postgresql = mkOption {
      default = null;
      description = "Assemble a PostgreSQL storage URL at runtime. Leave unset for native storage settings.";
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
            description = "Imported IDR PostgreSQL client to use for connection defaults.";
          };
          host = mkOption {
            type = types.nonEmptyStr;
            default = client.host or "localhost";
            defaultText = lib.literalMD "The client’s host or localhost.";
            description = "Database host name or IP address.";
          };
          port = mkOption {
            type = types.ints.between 1 65535;
            default = client.port or 5432;
            defaultText = lib.literalMD "The client’s writer port or 5432.";
            description = "PostgreSQL writer port.";
          };
          database = mkOption {
            type = types.nonEmptyStr;
            default = client.database or "gatus";
            defaultText = lib.literalMD "The client’s database or gatus.";
            description = "Existing database dedicated to this monitor.";
          };
          user = mkOption {
            type = types.nonEmptyStr;
            default = client.user or "gatus";
            defaultText = lib.literalMD "The client’s user or gatus.";
            description = "PostgreSQL role that owns the Gatus tables.";
          };
          password = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "Password for the database user. Omit with an IDR PostgreSQL client.";
          };
          sslmode = mkOption {
            type = types.enum ["disable" "allow" "prefer" "require" "verify-ca" "verify-full"];
            default =
              if config.client == null
              then "prefer"
              else "disable";
            defaultText = lib.literalMD "disable with an IDR PostgreSQL client, otherwise prefer.";
            description = "PostgreSQL TLS mode.";
          };
        };
      }));
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Gatus ${unit} a private network namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = (types.ints.between 1 65535).check port && lib.isString address && address != "" && (top.idr-lib.normalizeHost address == address);
        message = "Use a valid Gatus web port and put brackets around IPv6 listener addresses on ${unit}.";
      }
      {
        assertion = !mesh.singleton.enable || (mesh.enable && kind == "postgres");
        message = "Gatus singleton ${unit} needs an enabled mesh and a shared PostgreSQL database.";
      }
      {
        assertion = postgresql == null || ((storage.type or "postgres") == "postgres" && !(storage ? path));
        message = "When idr.gatus.postgresql provides the storage URL on ${unit}, omit settings.storage.path and use PostgreSQL storage.";
      }
      {
        assertion = postgresql == null || postgresql.client == null || clients ? ${postgresql.client};
        message = "Import the PostgreSQL client named by idr.gatus.postgresql.client on ${unit}.";
      }
      {
        assertion = lib.elem kind ["memory" "sqlite" "postgres"];
        message = "Choose memory, sqlite or postgres for Gatus storage on ${unit}.";
      }
      {
        assertion = !sqlite || (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path for the Gatus SQLite database on ${unit}.";
      }
      {
        assertion =
          protected settings
          && (kind != "postgres" || postgresql != null || isSecret (storage.path or null) || builtins.match ".*://[^/@]*:[^/@]*@.*" (storage.path or "") == null);
        message = "Use Gatus secret references on ${unit} for credentials. Supply PostgreSQL passwords through idr.gatus.postgresql.password or give the URL as a secret.";
      }
    ];

    idr.gatus.settings.web = {
      address = mkDefault "[::]";
      port = mkDefault 8080;
    };
    idr.secrets-used = secrets;
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) secrets);
    idr.mesh.healthChecks.ready = mkIf mesh.enable (let
      check = {
        inherit port;
        host = localHost;
      };
    in
      if (settings.web.tls or null) != null
      then {tcp = check;}
      else {http = check // {path = "/health";};});

    configData."gatus.json".source = template;
    process.argv = [(lib.getExe cfg.package)];
    systemd.service = {
      description = "Gatus ${unit}";
      environment.GATUS_CONFIG_PATH = "/run/${instance}/config.yaml";
      reloadTriggers = [template];
      # A switch through memory storage must not lose the list of checks
      # still writing to the old database before Gatus polls the next file.
      restartTriggers = [kind];
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        StateDirectory = mkIf sqlite instance;
        StateDirectoryMode = "0700";
        WorkingDirectory =
          if sqlite
          then "/var/lib/${instance}"
          else "/run/${instance}";
        UMask = "0077";
        SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
        AmbientCapabilities = lib.optional (port < 1024) "CAP_NET_BIND_SERVICE";
        ExecStartPre = [(deploy "start")];
        ExecReload = [(deploy "reload")];
        RestartSec = 5;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
  };
}
