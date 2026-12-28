top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.vaultwarden;
  unit = config.systemd.unitName;
  instance = "vaultwarden-${unit}";
  singleton = mesh.singleton.enable;
  settings = lib.filterAttrs (_: value: value != null) cfg.settings;
  password = cfg.postgresql.password or null;
  databaseUrl = settings.DATABASE_URL or "sqlite";
  sqlite = cfg.postgresql == null && lib.isString databaseUrl && lib.hasPrefix "sqlite" databaseUrl;
  # Without any of these the data folder holds only temporary files.
  stateful = sqlite || cfg.attachments.enable || cfg.signingKey == null;
  dataFolder =
    if stateful
    then "/var/lib/${instance}"
    else cfg.runtimeDirectory;
  health = "${cfg.origin.path}/alive";
  # An upgrade migrates the schema before the server answers.
  startupSeconds = 120;
  escape = lib.replaceStrings ["%"] ["%%"];
  owned = {
    DATA_FOLDER = dataFolder;
    DOMAIN = escape cfg.client.url;
    ENV_FILE = "/dev/null";
    ROCKET_ADDRESS = "::";
    ROCKET_PORT = toString cfg.port;
    WEB_VAULT_FOLDER = "${cfg.webVaultPackage}/share/vaultwarden/vault";
  };
  reserved = lib.attrNames owned ++ ["RSA_KEY_FILENAME" "ROCKET_TLS"] ++ lib.optional (cfg.postgresql != null) "DATABASE_URL";
  invalid = lib.filter (name: builtins.match "[A-Z][A-Z0-9_]*" name == null || lib.elem name reserved || lib.elem (lib.removeSuffix "_FILE" name) reserved) (lib.attrNames settings);
  # The settings of Vaultwarden's type Pass that are not identifiers.
  sensitive = ["ADMIN_TOKEN" "DUO_SKEY" "HIBP_API_KEY" "PUSH_INSTALLATION_KEY" "SMTP_PASSWORD" "SSO_CLIENT_SECRET" "YUBICO_SECRET_KEY"];
  exposed =
    lib.filter (name: settings ? ${name} && !isSecret settings.${name}) sensitive
    ++ lib.optional (lib.isString databaseUrl && builtins.match "[^:]+://[^/@]*:[^@]*@.*|.*[?&]password=.*" databaseUrl != null) "DATABASE_URL";
  secrets =
    lib.filterAttrs (_: isSecret) settings
    // lib.optionalAttrs (cfg.signingKey != null) {"signing.pem" = cfg.signingKey;}
    // lib.optionalAttrs (password != null) {PGPASSWORD = password;};
  start = pkgs.writers.writeNu "vaultwarden-start" (builtins.readFile ./start.nu);
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./database.nix top)
    (lib.modules.importApply ./sso.nix top)
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "Vaultwarden ${unit} trusts a single signing key. Replacing it signs everybody out and voids open invitations." [cfg.signingKey])
  ];

  options.idr.vaultwarden = {
    package = mkOption {
      type = types.package;
      default =
        if cfg.postgresql == null
        then pkgs.vaultwarden
        else pkgs.vaultwarden-postgresql;
      defaultText = lib.literalMD "`pkgs.vaultwarden-postgresql` with `postgresql`, otherwise `pkgs.vaultwarden`, which supports SQLite.";
      description = "Vaultwarden server, built for the database in use.";
    };
    webVaultPackage = mkOption {
      type = types.package;
      default = cfg.package.webvault;
      defaultText = lib.literalExpression "config.idr.vaultwarden.package.webvault";
      description = "Web vault that the server delivers to browsers.";
    };
    domain = mkOption {
      type = types.strMatching "https?://([a-zA-Z0-9.-]+|[[][0-9A-Fa-f:.]+[]])(:[1-9][0-9]{0,4})?(/[a-zA-Z0-9._~-]+)*/?";
      example = "https://vault.example.com";
      description = "Public URL of the server, with an optional path. Browsers need HTTPS to open a vault.";
    };
    origin = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      readOnly = true;
      description = "Scheme, authority and path of the public URL, without a trailing slash.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8222;
      description = "HTTP port in the service's private network namespace.";
    };
    runtimeDirectory = mkOption {
      type = types.path;
      internal = true;
      readOnly = true;
      default = "/run/${instance}";
      description = "Directory that lasts as long as the server's process.";
    };
    signingKey = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = ''
        RSA private key in PEM that signs sessions and invitations. Every
        candidate of a singleton needs the same key. Null generates one in the
        data directory.
      '';
    };
    attachments.enable = mkOption {
      type = types.bool;
      default = !singleton;
      defaultText = lib.literalMD "true, except on a mesh singleton";
      description = ''
        Keep attachments and Sends with files in the data directory. On a
        singleton all candidates must see the same directory, set with
        idr.dataDirs.default. Without attachments, people can still send text.
      '';
    };
    settings = mkOption {
      type = types.submodule {
        freeformType = types.lazyAttrsOf (types.nullOr (types.oneOf [types.bool types.int types.str top.idr-lib.types.settingsSecret]));
        options = {
          SIGNUPS_ALLOWED = mkOption {
            type = types.bool;
            default = false;
            description = "Let anybody register. People with an invitation can join either way.";
          };
          DISABLE_ICON_DOWNLOAD = mkOption {
            type = types.bool;
            default = true;
            description = "Do not fetch website icons, for which the server needs access to the internet.";
          };
          CONFIG_FILE = mkOption {
            type = types.nullOr types.str;
            default = "${cfg.runtimeDirectory}/config.json";
            defaultText = lib.literalMD "a file in the service's runtime directory";
            description = ''
              File in which the admin page saves settings. Saved settings take
              precedence over the declared ones, so the default forgets them at
              the next start. Null keeps them in the data directory.
            '';
          };
        };
      };
      default = {};
      example = lib.literalExpression ''{ORG_CREATION_USERS = "dana@example.com"; SMTP_HOST = "smtp.example.com";}'';
      description = ''
        [Vaultwarden's settings](https://github.com/dani-garcia/vaultwarden/blob/1.37.5/.env.template)
        by their environment names. Vaultwarden reads a secret from its file.
        Null leaves a setting at Vaultwarden's own default.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = mkIf stateful "/var/lib/private/${instance}";
    })
    {
      assertions = [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Give Vaultwarden ${unit} a private network namespace with idr.mesh.id or idr.network.join.";
        }
        {
          assertion = !singleton || (mesh.enable && !sqlite && cfg.signingKey != null);
          message = "The candidates of the Vaultwarden singleton ${unit} need the mesh, a shared database in idr.vaultwarden.postgresql or settings.DATABASE_URL, and one idr.vaultwarden.signingKey.";
        }
        {
          assertion = !stateful || (singleton && !cfg.attachments.enable) || (config.idr.dataDirs.default.path or null) != null;
          message = "Set idr.dataDirs.default.path to preserve the data of Vaultwarden ${unit}. It holds the SQLite database, attachments and a generated signing key. With PostgreSQL, a signingKey and attachments.enable = false there is none.";
        }
        {
          assertion = invalid == [];
          message = "Remove ${lib.concatStringsSep ", " invalid} from idr.vaultwarden.settings of ${unit}. Use upper-case environment names, and the options beside settings for the URL, port, data folder, signing key and database. A proxy provides HTTPS.";
        }
        {
          assertion = exposed == [];
          message = "Use a secret for ${lib.concatStringsSep ", " exposed} in idr.vaultwarden.settings of ${unit}.";
        }
      ];

      idr.vaultwarden = {
        origin = let
          part = lib.elemAt (builtins.match "(https?)://([^/]+)(/.*)?" (lib.removeSuffix "/" cfg.domain));
        in {
          scheme = part 0;
          authority = part 1;
          path = toString (part 2);
        };
        settings = mkIf (!cfg.attachments.enable) (lib.genAttrs ["USER_ATTACHMENT_LIMIT" "ORG_ATTACHMENT_LIMIT" "USER_SEND_LIMIT"] (_: mkDefault 0));
      };
      idr.secrets-used = lib.attrValues secrets;
      idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) (lib.attrValues secrets));
      # Vaultwarden's HTTP client reads the resolver file once.
      idr.network.onResolversChange = mkDefault "restart";
      idr.mesh = mkIf mesh.enable {
        healthChecks.ready.http = {
          inherit (cfg) port;
          host = "::1";
          path = health;
        };
        singleton.healthTimeoutSeconds = mkIf singleton (mkDefault startupSeconds);
      };

      process.argv = lib.optional (password != null) (toString start) ++ [(lib.getExe cfg.package)];
      systemd.service = {
        description = "Vaultwarden ${unit}";
        environment =
          lib.mapAttrs' (name: value:
            if isSecret value
            then lib.nameValuePair "${name}_FILE" "%d/${name}"
            else
              lib.nameValuePair name (
                if lib.isBool value
                then lib.boolToString value
                else escape (toString value)
              ))
          settings
          // owned
          # Vaultwarden appends .pem.
          // lib.optionalAttrs (cfg.signingKey != null) {RSA_KEY_FILENAME = "%d/signing";};
        serviceConfig = {
          Type = "exec";
          DynamicUser = true;
          UMask = "0077";
          RuntimeDirectory = instance;
          RuntimeDirectoryMode = "0700";
          StateDirectory = mkIf stateful instance;
          StateDirectoryMode = mkIf stateful "0700";
          LoadCredential = lib.mapAttrsToList (name: secret: "${name}:${secret.path}") secrets;
          ExecStartPost = [(top.idr-lib.waitForHttp pkgs unit "http://[::1]:${toString cfg.port}${health}")];
          AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
          TimeoutStartSec = mkDefault startupSeconds;
        };
      };
    }
  ];
}
