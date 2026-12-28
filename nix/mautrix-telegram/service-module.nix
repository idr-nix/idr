top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret shortHash;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.mautrix-telegram;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  instance = "mautrix-telegram-${unit}";
  file = "/run/${instance}/config.yaml";
  shared = cfg.ha != null;
  storage = "${unit}-storage";
  attach = "${storage}-ceph-${
    if shared
    then cfg.ha.client
    else ""
  }-attach";
  mount = "/srv/${instance}";
  state =
    if shared
    then "${mount}/data"
    else "/var/lib/${instance}";

  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of mautrix-telegram configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;
  defaults = raw: let
    supplied = top.idr-lib.mapSettingsSecrets lib.id raw;
    port = supplied.appservice.port or 29317;
    callback =
      if mesh.enable
      then "${mesh.id}.mesh"
      else top.idr-lib.normalizeHost host;
  in
    lib.recursiveUpdate {
      appservice =
        {
          id = "telegram";
          hostname = "[::]";
          inherit port;
        }
        // lib.optionalAttrs (mesh.enable || isHttp supplied) {
          address = "http://${callback}:${toString port}";
        };
      database = lib.optionalAttrs (!(lib.hasPrefix "postgres" (supplied.database.type or ""))) {
        # After a takeover, the homeserver does not send again what the
        # bridge has acknowledged.
        type =
          if shared
          then "sqlite3-fk-wal-fullsync"
          else "sqlite3-fk-wal";
        uri = "file:${state}/mautrix-telegram.db?_txlock=immediate";
      };
      provisioning.shared_secret = "disable";
      # The level debug logs requests with the text of messages. Upstream also
      # writes a file below the working directory.
      logging = {
        min_level = "info";
        writers = [
          {
            type = "stdout";
            format = "json";
          }
        ];
      };
    }
    supplied;
  inherit (cfg) settings;
  appservice = settings.appservice;
  homeserver = settings.homeserver or {};
  network = settings.network or {};
  encryption = settings.encryption or {};
  domain = homeserver.domain or "";
  database = settings.database.uri or null;
  postgresql = lib.hasPrefix "postgres" settings.database.type;

  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "mautrix-telegram";
    settings = lib.recursiveUpdate settings {
      # The bridge joins the host and the port with a colon.
      appservice.hostname = top.idr-lib.normalizeHost appservice.hostname;
    };
  };
  generate = source:
    pkgs.runCommand "mautrix-telegram-registration.json" {} ''
      ${pkgs.writers.writeNu "mautrix-telegram-registration" (builtins.readFile ./registration.nu)} \
        ${lib.escapeShellArgs [(lib.getExe cfg.package) source domain cfg.senderLocalpart]} "$out"
    '';
  # Only what the registration depends on, so that other changes to the
  # bridge leave the homeserver's machine as it is.
  registration = let
    pick = names: lib.filterAttrs (name: _: lib.elem name names);
    refuse = _: throw "The registration of the Telegram bridge ${unit} is built before its secrets are known: use no secret for homeserver.domain, or for the appservice's id, address, bot.username and username_template.";
  in
    generate (pkgs.writeText "mautrix-telegram-registration-settings.json" (builtins.toJSON (top.idr-lib.mapSettingsSecrets refuse {
      homeserver = {inherit domain;};
      appservice =
        # The bridge gives this msc4190 precedence over the one of encryption.
        pick ["id" "address" "username_template" "ephemeral_events" "msc4190"] appservice
        // {bot = pick ["username"] (appservice.bot or {});};
      encryption = pick ["appservice" "msc4190"] encryption;
    })));

  # With a websocket the bridge runs no HTTP server.
  isHttp = value: !(lib.hasPrefix "/" (value.appservice.hostname or "")) && !(value.homeserver.websocket or false);
  http = isHttp settings;
  bare = lib.removeSuffix "]" (lib.removePrefix "[" appservice.hostname);
  host = lib.defaultTo bare (top.idr-lib.listenerAddress (
    if bare == ""
    then "::"
    else bare
  ));
  probe = path: {
    inherit host path;
    inherit (appservice) port;
  };
  live = "/_matrix/mau/live";

  # The bridge would pick a new value for each of these at every start.
  generated =
    lib.optional (encryption.allow or false) (encryption.pickle_key or null)
    ++ lib.optional (settings.public_media.enabled or false) (settings.public_media.signing_key or null)
    ++ lib.optional (settings.direct_media.enabled or false) (settings.direct_media.server_key or null);
  secretValues =
    [
      (network.proxy.password or null)
      (encryption.pickle_key or null)
      settings.provisioning.shared_secret
      (settings.public_media.signing_key or null)
      (settings.direct_media.server_key or null)
      (settings.analytics.token or null)
    ]
    ++ lib.attrValues (settings.double_puppet.secrets or {});
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "The Telegram bridge on ${unit} and the homeserver accept only one token per direction. Change the registration together."
      [(appservice.as_token or null) (appservice.hs_token or null)])
    (top.idr-lib.blockSecretRotation "The Telegram bridge on ${unit} needs encryption.pickle_key to read existing encrypted state." [
      (encryption.pickle_key or null)
    ])
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.mautrix-telegram = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.mautrix-telegram;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.mautrix-telegram";
      description = "Package providing the Go release of mautrix-telegram.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      apply = defaults;
      description = ''
        The bridge's native configuration, with Telegram's settings under
        `network`. Use runtime secrets in place of values. The bridge listens
        on `[::]:29317` and keeps an SQLite database by default. The
        provisioning API is off until you set its `shared_secret`.
        For HTTP, `appservice.address` defaults to the service's mesh name
        or the local listener outside the mesh.
      '';
    };
    databasePassword = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "Password to insert at startup in the PostgreSQL URL of settings.database.uri, after its user name.";
    };
    senderLocalpart = mkOption {
      type = types.strMatching "[a-z0-9._=/+-]+";
      default = "bridge-${shortHash 24 appservice.id}";
      defaultText = lib.literalMD "a name derived from `settings.appservice.id`";
      description = "Localpart of the homeserver user that stands for the registration. The bridge acts as its bot instead, whose name must differ.";
    };
    registration = mkOption {
      type = types.functionTo top.idr-lib.types.secretSource;
      readOnly = true;
      description = "Source of the bridge's registration, for the homeserver's machine to provide as a secret of its own. Takes the `pkgs` of that machine, which may have another architecture.";
    };
    ha = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          user = mkOption {
            type = types.strMatching "[A-Za-z_][A-Za-z0-9_.-]*";
            description = "System account with the same UID and primary GID on every candidate.";
          };
          client = mkOption {
            type = types.nonEmptyStr;
            description = "Ceph client configured in services.storage.";
          };
          image = mkOption {
            type = types.nonEmptyStr;
            description = "Exclusive RBD pool/image for the database.";
          };
        };
      });
      default = null;
      description = "Run one active instance on the mesh with its SQLite database on exclusive Ceph RBD storage. With PostgreSQL, enable the mesh singleton alone.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !http || lib.elem bare ["::1" "127.0.0.1"] || !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "The Telegram bridge ${unit} needs a private namespace for a non-loopback listener. Set idr.mesh.id or idr.network.join.";
        }
        {
          assertion = (homeserver.address or "") != "" && lib.isString domain && !(lib.elem domain ["" "example.com"]);
          message = "Set homeserver.address and homeserver.domain in idr.mautrix-telegram.settings on ${unit}. The bridge refuses the domain example.com.";
        }
        {
          assertion = isSecret (appservice.as_token or null) && isSecret (appservice.hs_token or null);
          message = "Supply appservice.as_token and appservice.hs_token in idr.mautrix-telegram.settings on ${unit} as two runtime secrets.";
        }
        {
          assertion = let
            id = network.api_id or (network.app_id or null);
          in
            lib.isInt id && id > 0 && isSecret (network.api_hash or (network.app_hash or null));
          message = "Set network.api_id to the number of your Telegram application and network.api_hash to a runtime secret in idr.mautrix-telegram.settings on ${unit}.";
        }
        {
          assertion = lib.subtractLists ["*" "example.com" "@admin:example.com"] (lib.attrNames (settings.bridge.permissions or {})) != [];
          message = "Give a user or a homeserver access in bridge.permissions of idr.mautrix-telegram.settings on ${unit}. The bridge does not start with `*` alone.";
        }
        {
          assertion = lib.all (value: isSecret value || lib.elem value [null "" "generate" "disable"]) secretValues;
          message = "Use runtime secrets for passwords, tokens and keys in idr.mautrix-telegram.settings on ${unit}.";
        }
        {
          assertion = lib.all isSecret generated;
          message = "Encryption needs encryption.pickle_key, public media public_media.signing_key and direct media direct_media.server_key as runtime secrets in idr.mautrix-telegram.settings on ${unit}: a generated value would change at every start.";
        }
        {
          assertion =
            if cfg.databasePassword != null
            then lib.isString database && builtins.match "postgres(ql)?://[^:/@]+@.+" database != null
            else isSecret database || (lib.isString database && builtins.match "postgres(ql)?://[^/@]*:[^/@]*@.*|.*password=.*" database == null);
          message = "Set database.uri in idr.mautrix-telegram.settings on ${unit} to a URL without a password, and supply the password in idr.mautrix-telegram.databasePassword.";
        }
        {
          assertion = let
            path = lib.head (lib.splitString "?" (lib.removePrefix "file:" database));
          in
            # SQLite decodes % in a file: URI, which could hide a `..`.
            postgresql || (lib.isString database && lib.hasPrefix "${state}/" path && lib.path.subpath.isValid (lib.removePrefix "${state}/" path) && !(lib.hasInfix "%" path));
          message = "Keep the SQLite database of ${unit} in ${state}.";
        }
        {
          assertion =
            if shared
            then mesh.enable && mesh.singleton.enable
            else !mesh.singleton.enable || (mesh.enable && postgresql);
          message = "Takeover of the Telegram bridge ${unit} needs the mesh and either idr.mautrix-telegram.ha for its SQLite database or PostgreSQL.";
        }
      ];

      idr.mautrix-telegram.registration = recipientPkgs: {
        secrets = {
          AS_TOKEN = top.idr-lib.secretSourceOf appservice.as_token;
          HS_TOKEN = top.idr-lib.secretSourceOf appservice.hs_token;
        };
        exec = "${recipientPkgs.writers.writeNu "mautrix-telegram-registration-tokens" (builtins.readFile ./registration-tokens.nu)} ${lib.escapeShellArgs [registration unit]}";
      };

      idr.secrets-used = rendered.secrets ++ lib.optional (cfg.databasePassword != null) cfg.databasePassword;
      idr.secrets-restarts = lib.unique (rendered.restartTargets ++ lib.optional (cfg.databasePassword != null) cfg.databasePassword.restartTarget);

      # The bridge is ready once the homeserver has reached it, so peers must
      # reach it before.
      idr.mesh.healthChecks = lib.mkIf (mesh.enable && http) {
        live.http = lib.mapAttrs (_: lib.mkDefault) (probe live);
        ready = {
          http = lib.mapAttrs (_: lib.mkDefault) (probe "/_matrix/mau/ready");
          required = lib.mkDefault false;
        };
      };

      process.argv = [(lib.getExe cfg.package) "--no-update" "--config" file];
      systemd.service = {
        description = "Matrix-Telegram bridge ${unit}";
        # Fails the build when the bridge cannot read its settings.
        restartTriggers = [(generate rendered.placeholders)];
        serviceConfig =
          {
            Type = "exec";
            DynamicUser = !shared;
            RuntimeDirectory = instance;
            RuntimeDirectoryMode = "0700";
            UMask = "0077";
            LoadCredential = rendered.credentials ++ lib.optional (cfg.databasePassword != null) "database-password:${cfg.databasePassword.path}";
            ExecStartPre =
              [(rendered.render file)]
              ++ lib.optional (cfg.databasePassword != null)
              "${pkgs.writers.writeNu "mautrix-telegram-database-password" (builtins.readFile ./database-password.nu)} ${file} \${CREDENTIALS_DIRECTORY}/database-password";
            # The server starts after the database's migrations.
            ExecStartPost = lib.mkIf http (top.idr-lib.waitForHttp pkgs "mautrix-telegram" "http://${top.idr-lib.normalizeHost host}:${toString appservice.port}${live}");
            TimeoutStartSec = lib.mkDefault "10min";
            # The bridge exits when the homeserver refuses its token or cannot
            # reach it, as while the two machines deploy.
            Restart = "on-failure";
            RestartSec = "5s";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
          }
          // lib.optionalAttrs (!shared) {
            StateDirectory = instance;
            StateDirectoryMode = "0700";
          };
      };
    }
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = lib.mkIf (!shared && !postgresql) "/var/lib/private/${instance}";
    })
    (lib.mkIf shared {
      idr.mesh.singleton = {
        enable = true;
        units = [storage attach];
        # The lease's readiness clock starts before RBD attachment. Allow
        # its full 180 seconds, then 120 for migrations and health checks.
        healthTimeoutSeconds = lib.mkDefault 300;
      };
      services.storage = {
        imports = [top.self.modules.service.mesh];
        idr.ceph-client.${cfg.ha.client}.rbd.maps.${cfg.ha.image}.mount.path = mount;
      };
      systemd.service = {
        wants = ["${storage}.service"];
        after = ["${storage}.service" "${attach}.service"];
        partOf = ["${attach}.service"];
        serviceConfig.User = cfg.ha.user;
        serviceConfig.ReadWritePaths = [mount];
        serviceConfig.ExecStartPre = lib.mkBefore [
          # Inspect the host mount, before ReadWritePaths bind mounts it privately.
          "+${pkgs.util-linux}/bin/mountpoint -q ${mount}"
          "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${config.systemd.lib.escapeSystemdExecArgs [cfg.ha.user state]}"
        ];
      };
    })
  ];
}
