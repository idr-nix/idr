top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types mkDefault mkIf;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.imgproxy;
  unit = config.systemd.unitName;
  runtime = "imgproxy-${top.idr-lib.shortHash 16 unit}";
  file = "/run/${runtime}/settings.json";
  atom = types.oneOf [types.bool types.int types.float types.str top.idr-lib.types.settingsSecret];
  settings = lib.filterAttrs (_: v: v != null) cfg.settings;
  pairs = lib.attrValues cfg.signingPairs;
  fixed = lib.filter (p: p.rotation == null && p.key != null && p.salt != null) pairs;
  rotating = lib.concatMap (p:
    lib.optionals (p.rotation != null)
    (top.idr-lib.passwordOverlapFor (p.rotation.maxUrlLifetime + 172800) p.rotation.secret))
  pairs;
  keys = lib.toList (settings.IMGPROXY_KEY or []) ++ map (p: p.key) fixed;
  salts = lib.toList (settings.IMGPROXY_SALT or []) ++ map (p: p.salt) fixed;
  public = cfg.ingress.gateways != [];
  network = settings.IMGPROXY_NETWORK or "tcp";
  bind = settings.IMGPROXY_BIND or null;
  listener =
    if lib.isString bind
    then builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" bind
    else null;
  host =
    if listener == null
    then ""
    else lib.head listener;
  port =
    if listener == null
    then 8080
    else lib.toIntBase10 (lib.last listener);
  prefix = let
    path = settings.IMGPROXY_PATH_PREFIX or "";
  in
    if !lib.isString path || lib.elem path ["" "/"]
    then ""
    else "/" + lib.removePrefix "/" (lib.removeSuffix "/" path);
  checkHost =
    if host == "0.0.0.0" || (host == "" && network == "tcp4")
    then "127.0.0.1"
    else if lib.elem host ["" "[::]"]
    then "::1"
    else lib.removeSuffix "]" (lib.removePrefix "[" host);
  credentials = [
    "IMGPROXY_SECRET"
    "IMGPROXY_TRUSTED_SIGNATURES"
    "IMGPROXY_GCS_KEY"
    "IMGPROXY_ABS_KEY"
    "IMGPROXY_SWIFT_API_KEY"
    "IMGPROXY_OPEN_TELEMETRY_CLIENT_KEY"
    "IMGPROXY_NEW_RELIC_KEY"
    "IMGPROXY_BUGSNAG_KEY"
    "IMGPROXY_HONEYBADGER_KEY"
    "IMGPROXY_AIRBRAKE_PROJECT_KEY"
    "IMGPROXY_SENTRY_DSN"
    "AWS_SECRET_ACCESS_KEY"
    "AWS_SESSION_TOKEN"
  ];
  # These variables already name files; keep even binary credentials intact.
  files = lib.filterAttrs (name: value:
    isSecret value
    && lib.elem name [
      "AWS_SHARED_CREDENTIALS_FILE"
      "AWS_CONFIG_FILE"
      "AWS_WEB_IDENTITY_TOKEN_FILE"
      "GOOGLE_APPLICATION_CREDENTIALS"
      "IMGPROXY_PRESETS_PATH"
      "IMGPROXY_WATERMARK_PATH"
      "IMGPROXY_FALLBACK_IMAGE_PATH"
    ])
  settings;
  text = value:
    if isSecret value
    then value
    else if lib.isBool value
    then lib.boolToString value
    else toString value;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = runtime;
    settings = {
      inherit rotating;
      environment = lib.mapAttrs (_: v: map text (lib.toList v)) (
        removeAttrs settings (lib.attrNames files)
        // lib.optionalAttrs (fixed != []) {
          IMGPROXY_KEY = keys;
          IMGPROXY_SALT = salts;
        }
      );
    };
  };
  secrets = rendered.secrets ++ lib.attrValues files;
  start = pkgs.writers.writeNu "imgproxy-start" (builtins.readFile ./pair.nu + builtins.readFile ./start.nu);
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ingress.nix {
      inherit top prefix public settings host network;
      signed = keys != [] || rotating != [];
    })
    (lib.modules.importApply ./signing.nix {inherit top prefix;})
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "imgproxy ${unit} keeps both signing pairs until every issuer and outstanding URL has switched. Set rotate = null and add a second pair." (keys ++ salts))
  ];

  options.idr.imgproxy = {
    package = lib.mkPackageOption pkgs "imgproxy" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = port;
      defaultText = lib.literalMD "The port in `settings.IMGPROXY_BIND`, or 8080.";
      description = "HTTP port in the private namespace for clients and the ingress.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf (types.nullOr (types.either atom (types.listOf atom)));
      default = {};
      description = ''
        Native imgproxy and object storage environment variables. Lists join with
        commas. Provide IMGPROXY_KEY and IMGPROXY_SALT as corresponding lists of
        runtime secrets, one hex value per file. A secret in a file setting such
        as AWS_SHARED_CREDENTIALS_FILE supplies its path.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give imgproxy ${unit} a private namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion =
          if network == "unix"
          then !mesh.enable && lib.isString bind && lib.hasPrefix "/" bind
          else lib.elem network ["tcp" "tcp4" "tcp6"] && (bind == null || (listener != null && cfg.port == port));
        message = "Give imgproxy ${unit} a TCP listener matching idr.imgproxy.port, or a Unix socket outside the mesh.";
      }
      {
        assertion = lib.isString (settings.IMGPROXY_PATH_PREFIX or "") && builtins.match "[^?#[:space:]]*" prefix != null;
        message = "Use a plain URL path for imgproxy ${unit}'s IMGPROXY_PATH_PREFIX.";
      }
      {
        assertion = lib.length keys == lib.length salts && lib.all isSecret (keys ++ salts);
        message = "Give imgproxy ${unit} one IMGPROXY_SALT secret per IMGPROXY_KEY secret.";
      }
      {
        assertion = lib.all (name:
          builtins.match "[a-zA-Z_][a-zA-Z0-9_]*" name
          != null
          && (!lib.elem name credentials || lib.all isSecret (lib.toList settings.${name}))) (lib.attrNames settings);
        message = "Use environment variable names and runtime secrets for imgproxy ${unit}'s credentials.";
      }
      {
        # External env loaders can overwrite even the declared signing keys.
        assertion =
          lib.intersectLists (lib.attrNames settings) [
            "IMGPROXY_ENV_LOCAL_FILE_PATH"
            "IMGPROXY_ENV_AWS_SECRET_ID"
            "IMGPROXY_ENV_AWS_SSM_PARAMETERS_PATH"
            "IMGPROXY_ENV_GCP_SECRET_ID"
          ]
          == [];
        message = "Configure imgproxy ${unit} in settings with runtime secret references instead of another configuration source.";
      }
    ];

    idr.imgproxy.settings = {
      # Access logs at info include the entire signed request URL.
      IMGPROXY_LOG_LEVEL = mkDefault "error";
      IMGPROXY_MAX_REDIRECTS = mkIf public (mkDefault 0);
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.mesh.healthChecks.ready.http = mkIf mesh.enable {
      host = checkHost;
      inherit (cfg) port;
      path = "${prefix}/health";
    };
    idr.network.restartOnAddressChange = mkDefault (mesh.enable && !lib.elem host ["" "0.0.0.0" "[::]" "127.0.0.1" "[::1]" "localhost"]);
    process.argv = [start (lib.getExe cfg.package) file];
    systemd.service = {
      description = "imgproxy ${unit}";
      environment =
        lib.mapAttrs (name: _: "/run/credentials/${unit}.service/${name}") files
        // lib.optionalAttrs (bind == null) {IMGPROXY_BIND = ":${toString cfg.port}";};
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        AmbientCapabilities = lib.optional (network != "unix" && cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        LoadCredential = rendered.credentials ++ lib.mapAttrsToList (name: value: "${name}:${toString value.path}") files;
        ExecStartPre = rendered.render file;
      };
    };
  };
}
