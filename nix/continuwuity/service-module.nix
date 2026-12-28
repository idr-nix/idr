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
  cfg = config.idr.continuwuity;
  unit = config.systemd.unitName;
  instance = "continuwuity-${unit}";
  runtime = "/run/${instance}";
  shared = cfg.ha != null;
  storage = "${unit}-storage";
  attach = "${storage}-ceph-${
    if shared
    then cfg.ha.client
    else ""
  }-attach";
  mount = "/srv/${instance}";
  inherit (cfg.settings) global;
  state = global.database_path;
  directory = lib.removePrefix "/var/lib/" state;

  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Continuwuity configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;
  native = types.submodule {freeformType = types.attrsOf json;};
  defaults = raw: let
    supplied = top.idr-lib.mapSettingsSecrets lib.id raw;
    values = supplied.global or {};
  in
    lib.recursiveUpdate {
      global =
        {
          database_path =
            if shared
            then "${mount}/data"
            else "/var/lib/${instance}";
          allow_announcements_check = false;
          allow_federation = false;
          allow_registration = false;
          # Respect the TTL of mesh records, including negative answers during takeover.
          dns_min_ttl = 0;
          dns_min_ttl_nxdomain = 0;
        }
        // lib.optionalAttrs (!(values ? unix_socket_path)) {
          address = ["::"];
          port = 8008;
        }
        // lib.optionalAttrs (values ? oauth.oidc) {
          # The first delegated login must not grant admin rights.
          force_disable_first_run_mode = true;
          oauth.oidc.prompt_for_localpart = false;
        };
    }
    supplied;
  unix = global ? unix_socket_path;
  addresses = lib.toList (global.address or []);
  ports = lib.toList (global.port or []);
  oidc = global.oauth.oidc or null;
  rtc = global.matrix_rtc.livekit or null;
  smtp = global.smtp or null;
  serverName = global.server_name or "";
  server = builtins.match "([A-Za-z0-9.-]+|[[]([:.0-9A-Fa-f]+)[]])(:([0-9]{1,5}))?" serverName;
  url = scheme: value:
    lib.isString value && builtins.match "${scheme}s?://[^[:space:]/?#:][^[:space:]]*" value != null;
  secretValues = [
    (global.turn_secret or null)
    (global.turn_password or null)
    (global.registration_token or null)
    (global.emergency_password or null)
    (global.recaptcha_private_site_key or null)
    (global.prometheus_metrics_token or null)
    (global.antispam.draupnir.secret or null)
    (global.antispam.meowlnir.secret or null)
    (oidc.client_secret or null)
    (rtc.api_secret or null)
  ];
  validApplication = id: app:
    (id != "")
    && (app.id or id) == id
    && (app.sender_localpart or "") != ""
    && isSecret (app.as_token or null)
    && isSecret (app.hs_token or null);
  registration = id: "${runtime}/appservice-${shortHash 24 id}.json";
  settings =
    cfg.settings
    // {
      global =
        global
        // {
          first_account_token_path = "${runtime}/first-account-token";
          appservice_registration_files = (global.appservice_registration_files or {}) // lib.mapAttrs (id: _: registration id) cfg.appservices;
        };
    };
  rendered = import ./render-settings.nix {
    inherit top lib pkgs unit settings;
    inherit (cfg) smtpPassword;
    appservices = lib.mapAttrs (id: app: {namespaces = {};} // app // {inherit id;}) cfg.appservices;
  };
  # A refused registration ends the first start after the database exists, but
  # before Continuwuity creates media, which every later start requires.
  # RocksDB's CURRENT marks an existing database. Its missing media must stay an
  # error: with prune_missing_media, an empty directory erases the media records.
  createMedia = pkgs.writers.writeNu "continuwuity-media" ''
    def main [database: path] {
      if not ($database | path join CURRENT | path exists) {
        mkdir ($database | path join media)
      }
    }
  '';
  versionPath = "/_matrix/client/versions";
  probe =
    if unix
    then {
      exec = [(lib.getExe pkgs.curl) "--fail" "--silent" "--noproxy" "*" "--unix-socket" global.unix_socket_path "http://localhost${versionPath}"];
    }
    else let
      listener = {
        host = top.idr-lib.listenerAddress (
          if addresses == []
          then "::"
          else lib.head addresses
        );
        port =
          if ports == []
          then 8008
          else lib.head ports;
      };
    in
      if global ? tls.certs && !(global.tls.dual_protocol or false)
      then {tcp = listener;}
      else {http = listener // {path = versionPath;};};
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [
    preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    telemetry
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "Matrix on ${unit} and its bridges accept only one token per direction. Change the registration together."
      (lib.concatMap (app: [(app.as_token or null) (app.hs_token or null)]) (lib.attrValues cfg.appservices)))
  ];

  options.idr.continuwuity = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.continuwuity;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.continuwuity";
      description = "Continuwuity package with file-managed appservices, private bootstrap and MatrixRTC support.";
    };
    settings = mkOption {
      type = native;
      default = {};
      apply = defaults;
      description = ''
        Continuwuity TOML, including the `global` section. Use runtime secrets in
        place of values or credential paths. Lists concatenate. The default TCP
        listener is `[::]:8008`. Registration, federation and announcement
        checks default to disabled.
        With OIDC, delegated names come from the provider and the first login
        does not make an administrator by default.
      '';
    };
    appservices = mkOption {
      type = types.attrsOf native;
      default = {};
      description = ''
        Matrix application-service registrations keyed by ID. Supply the
        registration's `as_token` and `hs_token` as runtime secrets. The
        homeserver reads these files separately from its database registrations.
      '';
    };
    smtpPassword = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "Password to insert at startup in global.smtp.connection_uri after the username.";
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
            description = "Exclusive RBD pool/image for the database, signing keys and media.";
          };
        };
      });
      default = null;
      description = "Run one active instance on the mesh with exclusive Ceph RBD storage.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion =
            lib.isString serverName
            && server != null
            && serverName != "your.server.name"
            && lib.stringLength serverName <= 261
            && (lib.elemAt server 1 == null || top.idr-lib.isIPv6 (lib.elemAt server 1))
            && (lib.elemAt server 3 == null || lib.toIntBase10 (lib.elemAt server 3) <= 65535);
          message = "Set idr.continuwuity.settings.global.server_name on ${unit} to the permanent Matrix server name.";
        }
        {
          assertion = shared == config.idr.mesh.singleton.enable && (!shared || config.idr.mesh.enable);
          message = "Use idr.continuwuity.ha on ${unit} for a mesh singleton with shared storage.";
        }
        {
          assertion =
            unix
            || !lib.elem config.idr.network.namespace ["root" "physical"]
            || lib.all (host: lib.elem host ["::1" "127.0.0.1"]) addresses;
          message = "Continuwuity on ${unit} needs a private namespace for non-loopback listeners. Set idr.mesh.id or idr.network.join.";
        }
        {
          assertion =
            if shared
            then state == "${mount}/data"
            else
              lib.hasPrefix "/var/lib/" state
              && (lib.head (lib.splitString "/" directory)) != "private"
              && lib.all (part: builtins.match "[A-Za-z0-9_@+.-]+" part != null && !lib.elem part ["." ".."]) (lib.splitString "/" directory);
          message = "Use the mounted data directory for Continuwuity HA or a StateDirectory under /var/lib for ${unit}.";
        }
        {
          assertion =
            if unix
            then !(global ? address)
            else
              (addresses != [])
              && lib.all (host: top.idr-lib.listenerAddress host != null) addresses
              && ports != []
              && lib.all (types.ints.between 1 65535).check ports;
          message = "Configure either a unix_socket_path or nonempty IP addresses and TCP ports on ${unit}.";
        }
        {
          assertion = (global ? tls.certs) == (global ? tls.key);
          message = "Set tls.certs and tls.key together for Continuwuity on ${unit}.";
        }
        {
          assertion = lib.all (value: value == null || isSecret value || value == "") secretValues;
          message = "Use runtime secrets for passwords, tokens and signing secrets in idr.continuwuity.settings on ${unit}.";
        }
        {
          assertion = rendered.validPaths;
          message = "Continuwuity credentials on ${unit} need runtime secrets or paths outside the Nix store.";
        }
        {
          assertion = !(global ? first_account_token_path);
          message = "IDR manages the Continuwuity first-account token path on ${unit}.";
        }
        {
          assertion = lib.intersectAttrs cfg.appservices (global.appservice_registration_files or {}) == {};
          message = "Each Continuwuity registration ID on ${unit} belongs in appservices or appservice_registration_files only once.";
        }
        {
          assertion = lib.all (id: validApplication id cfg.appservices.${id}) (lib.attrNames cfg.appservices);
          message = "Each idr.continuwuity.appservices registration on ${unit} needs its matching ID, sender_localpart and two secret tokens.";
        }
        {
          assertion =
            (oidc == null)
            || (url "http" (oidc.discovery_url or null)
              && (oidc.client_id or "") != ""
              && (oidc ? client_secret || oidc ? client_secret_file));
          message = "Set an HTTP(S) discovery_url, client_id and client_secret or client_secret_file for Continuwuity OIDC on ${unit}.";
        }
        {
          assertion =
            (rtc == null)
            || (url "ws" (rtc.url or null)
              && (!(rtc ? api_url) || url "http" rtc.api_url)
              && (rtc.api_key or "") != ""
              && (rtc ? api_secret || rtc ? api_secret_file)
              && (rtc ? webhook_api_key) == (rtc ? webhook_secret_files)
              && (!(rtc ? webhook_api_key) || (rtc.webhook_api_key != "" && lib.isList rtc.webhook_secret_files && rtc.webhook_secret_files != [])));
          message = "Give MatrixRTC on ${unit} its WebSocket url, api_key and api_secret or api_secret_file. Use HTTP(S) for api_url. Set webhook_api_key and nonempty webhook_secret_files together.";
        }
        {
          assertion = smtp == null || ((smtp.sender or "") != "" && (smtp ? connection_uri || smtp ? connection_uri_file));
          message = "Set a sender and connection_uri or connection_uri_file in global.smtp on ${unit}.";
        }
        {
          assertion = let
            uri = smtp.connection_uri or null;
          in
            if cfg.smtpPassword != null
            then lib.isString uri && builtins.match "smtps?://[^:/@]+@.+" uri != null
            else !(lib.isString uri && builtins.match "smtps?://[^/@]+:[^/@]*@.*" uri != null);
          message = "Set global.smtp.connection_uri to an SMTP URL with username and supply its password in idr.continuwuity.smtpPassword on ${unit}.";
        }
      ];
      idr.secrets-used = rendered.secrets;
      idr.secrets-restarts = rendered.restartTargets;
      idr.mesh.healthChecks.ready = lib.mkIf config.idr.mesh.enable probe;
      # Hickory snapshots /etc/resolv.conf when the client service starts.
      idr.network.onResolversChange = lib.mkDefault "restart";
      process.argv = [(lib.getExe cfg.package) "--config" "${runtime}/continuwuity.toml"];
      systemd.service = {
        description = "Continuwuity Matrix homeserver ${unit}";
        serviceConfig =
          {
            Type = "notify";
            AmbientCapabilities = lib.optional (!unix && lib.any (port: lib.isInt port && port < 1024) ports) "CAP_NET_BIND_SERVICE";
            DynamicUser = !shared;
            User =
              if shared
              then cfg.ha.user
              else "continuwuity-${shortHash 16 unit}";
            RuntimeDirectory = instance;
            RuntimeDirectoryMode = "0700";
            UMask = "0077";
            LoadCredential = rendered.credentials;
            ExecStartPre = rendered.commands ++ lib.optional (settings.global.appservice_registration_files != {}) "${createMedia} ${state}";
            TimeoutStartSec = lib.mkDefault "10min";
            TimeoutStopSec = lib.mkDefault "4min";
            Restart = "on-failure";
            RestartSec = "5s";
          }
          // lib.optionalAttrs (!shared) {
            StateDirectory = directory;
            StateDirectoryMode = "0700";
          };
      };
    }
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = lib.mkIf (!shared) "/var/lib/private/${directory}";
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
        idr.ceph-client.${cfg.ha.client}.rbd.maps.${cfg.ha.image}.mount = {
          path = mount;
          # Continuwuity flushes the RocksDB WAL without syncing the host's page cache.
          options = ["sync"];
        };
      };
      systemd.service = {
        wants = ["${storage}.service"];
        after = ["${storage}.service" "${attach}.service"];
        partOf = ["${attach}.service"];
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
