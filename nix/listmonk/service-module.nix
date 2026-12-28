top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (config.idr) mesh;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.listmonk;
  unit = config.systemd.unitName;
  runtime = "listmonk-${unit}";
  file = "/run/${runtime}/config.toml";
  inherit (cfg.config) app db;
  ingress = with cfg.ingress; gateways ++ adminGateways ++ bounceGateways;
  address = app.address or "[::]:9000";
  listener =
    if lib.isString address
    then builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" address
    else null;
  host =
    if listener == null
    then ""
    else lib.head listener;
  port =
    if listener == null
    then 0
    else lib.toIntBase10 (lib.last listener);
  localHost =
    if host == "[::]"
    then "::1"
    else if lib.elem host ["" "0.0.0.0"]
    then "127.0.0.1"
    else lib.removeSuffix "]" (lib.removePrefix "[" host);
  # The time to apply database migrations grows with the subscriber history.
  startupSeconds =
    if cfg.manageSchema
    then 900
    else 180;
  start = pkgs.writers.writeNu "listmonk-start" (builtins.readFile ./start.nu);
  render = settings:
    top.idr-lib.secretSettings {
      inherit settings pkgs;
      name = runtime;
    };
  rendered = render (cfg.config
    // {
      app = {address = "[::]:${toString cfg.port}";} // app;
    });
  args =
    ["--config" file]
    ++ lib.optional cfg.passive "--passive"
    ++ lib.optionals (cfg.staticDir != null) ["--static-dir" (toString cfg.staticDir)]
    ++ lib.optionals (cfg.i18nDir != null) ["--i18n-dir" (toString cfg.i18nDir)];
  directory = description:
    mkOption {
      type = types.nullOr types.path;
      default = null;
      inherit description;
    };
  text = types.either types.str top.idr-lib.types.settingsSecret;
  validDB = key:
    if key == "port"
    then (types.ints.between 1 65535).check db.port
    else if lib.elem key ["max_open" "max_idle"]
    then lib.isInt db.${key}
    else if key == "ssl_mode"
    then lib.elem db.ssl_mode ["disable" "require" "verify-ca" "verify-full"]
    else if key == "password"
    then true
    else lib.elem key ["host" "user" "database" "max_lifetime" "params"] && lib.isString db.${key};
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./database.nix top)
    (lib.modules.importApply ./settings.nix top)
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./provision.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation
      "listmonk ${unit} accepts a single legacy API password. Create an API user and switch callers before retiring it."
      [app.admin_password or null])
  ];

  options.idr.listmonk = {
    package = lib.mkPackageOption pkgs "listmonk" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = port;
      defaultText = lib.literalMD "The port of `config.app.address`, or 9000.";
      description = "listmonk HTTP port in the service's private namespace.";
    };
    config = mkOption {
      type = types.submodule {
        options = {
          app = mkOption {
            type = types.lazyAttrsOf text;
            default = {};
            description = "The native TOML app table. The listener defaults to [::] and the service port.";
          };
          db = mkOption {
            type = types.lazyAttrsOf (types.either types.int text);
            default = {};
            description = "The native TOML db table. Supply the password as a secret.";
          };
        };
      };
      default = {};
      description = "Connection and listener settings from config.toml. Use `settings` for the values listmonk stores in PostgreSQL.";
    };
    passive = lib.mkEnableOption "listmonk's passive mode, which skips the campaign scanner";
    staticDir = directory "Directory of custom static assets and email templates to overlay on the embedded files.";
    i18nDir = directory "Directory of custom translations to load in place of the embedded translations.";
    localURL = mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      description = "HTTP endpoint for local helpers.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give listmonk ${unit} a private namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = !mesh.singleton.enable || mesh.enable;
        message = "Enable the mesh to elect a single active listmonk sender on ${unit}.";
      }
      {
        assertion = listener != null && (!(app ? address) || cfg.port == port);
        message = "Set listmonk ${unit} config.app.address to a host and port matching idr.listmonk.port. Put brackets around an IPv6 literal.";
      }
      {
        assertion = ingress == [] || !(lib.elem host ["localhost" "[::1]"] || builtins.match "[0-9.]+" host != null);
        message = "Use an HTTP listener reachable over IPv6 for the mesh ingress to listmonk ${unit}.";
      }
      {
        assertion =
          lib.all (key: lib.elem key ["address" "admin_username" "admin_password"]) (lib.attrNames app)
          && lib.all validDB (lib.attrNames db);
        message = "Use the native listmonk config.toml fields on ${unit}, with integer port and pool limits, and ssl_mode disable, require, verify-ca or verify-full. Put administration settings in idr.listmonk.settings.";
      }
      {
        assertion = !(app ? admin_password) || isSecret app.admin_password;
        message = "Use a secret reference for the legacy API password of listmonk ${unit}.";
      }
    ];
    idr.listmonk.localURL = "http://${top.idr-lib.normalizeHost localHost}:${toString cfg.port}";
    idr.secrets-used = rendered.secrets;
    idr.secrets-restarts = rendered.restartTargets;
    idr.mesh = mkIf mesh.enable {
      healthChecks.ready.http = {
        inherit (cfg) port;
        host = localHost;
        path = "/health";
      };
      singleton.healthTimeoutSeconds = mkIf mesh.singleton.enable (mkDefault startupSeconds);
    };
    idr.network.restartOnAddressChange = mkDefault (mesh.enable && !lib.elem host ["" "0.0.0.0" "127.0.0.1" "localhost" "[::]" "[::1]"]);
    process.argv =
      [(toString start) "start"]
      ++ cfg.applySettings
      ++ [(lib.getExe cfg.package) "--"]
      ++ args;
    systemd.service = {
      description = "listmonk ${unit}";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        UMask = "0077";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        LoadCredential = lib.subtractLists (render cfg.settings).credentials rendered.credentials;
        ExecStartPre = lib.mkBefore [(rendered.render file) "${start} configure ${file}"];
        ExecReload = ["${start} reload ${config.systemd.lib.escapeSystemdExecArgs cfg.applySettings} $MAINPID"];
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        RestartSec = 5;
        TimeoutStartSec = mkDefault startupSeconds;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
  };
}
