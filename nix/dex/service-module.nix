top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.dex;
  inherit (cfg) settings;
  unit = config.systemd.unitName;
  instance = "dex-${unit}";
  file = "/run/${instance}/config.json";
  storage = settings.storage.type or null;
  sqlite = storage == "sqlite3";
  dataDir = config.idr.dataDirs.default.path or null;

  # Dex takes the path of a file in these settings.
  fileKeys = [
    "ca"
    "caFile"
    "certFile"
    "clientAssertion"
    "clientCert"
    "clientKey"
    "clientSecretFile"
    "keyFile"
    "keytabPath"
    "kubeConfigFile"
    "rootCA"
    "serviceAccountFilePath"
    "tlsCert"
    "tlsClientCA"
    "tlsKey"
  ];
  secretKeys = [
    "bindPW"
    "clientSecret"
    "cookieEncryptionKey"
    "hash"
    "keystonePassword"
    "password"
    "secret"
    "token"
  ];
  mapSecrets = replace: let
    walk = key: value:
      if isSecret value
      then replace key value
      else if lib.isAttrs value && !(value ? outPath)
      then lib.mapAttrs walk (lib.filterAttrs (_: inner: inner != null) value)
      else if lib.isList value
      then map (walk key) value
      else value;
  in
    walk "";
  # The values below settings with one of the given names.
  valuesAt = keys: value:
    if isSecret value
    then []
    else if lib.isAttrs value && !(value ? outPath)
    then
      lib.concatLists (lib.mapAttrsToList (key: inner:
        if lib.elem key keys
        then [inner]
        else valuesAt keys inner)
      value)
    else if lib.isList value
    then lib.concatMap (valuesAt keys) value
    else [];

  files = lib.unique (lib.filter isSecret (valuesAt fileKeys settings));
  credential = secret: "file-${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  prepared = mapSecrets (key: secret:
    if lib.elem key fileKeys
    then "/run/credentials/${unit}.service/${credential secret}"
    else secret)
  settings;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = prepared;
  };
  # Settings that hold bytes take base64, and a cookie key of 16 characters.
  samples = mapSecrets (key: _:
    if key == "hash"
    then "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W"
    else "c2VjcmV0c2VjcmV0")
  prepared;
  verified = pkgs.runCommand "${instance}-verified" {} ''
    ${pkgs.writers.writeNu "dex-validate" (builtins.readFile ./validate.nu)} ${lib.getExe cfg.package} ${pkgs.writers.writeJSON "dex-samples.json" samples}
    touch "$out"
  '';

  rotatingIds = lib.concatMap (client: client.ids) (lib.filter (client: client.rotation != null) (lib.attrValues cfg.clients));
  health = "http://[::1]:${toString cfg.telemetryPort}/healthz/ready";

  belowSettings = loc:
    if loc == []
    then []
    else if lib.take 3 loc == ["idr" "dex" "settings"]
    then lib.drop 3 loc
    else belowSettings (lib.tail loc);
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Dex configuration values, merged by ID";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc: let
        path = belowSettings loc;
      in
        if lib.elem path [["connectors"] ["staticClients"] ["mfa" "authenticators"]]
        then "id"
        else if path == ["staticPasswords"]
        then "email"
        else null;
    })
    json
    ;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./clients.nix {inherit top json;})
    (lib.modules.importApply ./ingress.nix top)
    ./telemetry.nix
    (top.idr-lib.blockSecretRotation "Dex on ${unit} holds one value of this secret at a time. Configure client rotation, or change it together with the other side."
      (valuesAt ["secret" "clientSecret" "cookieEncryptionKey"] (settings
        // {
          staticClients = lib.filter (client: !lib.elem (client.id or null) rotatingIds) (lib.toList (settings.staticClients or []));
        })))
    ({options, ...}: {
      config = lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories.default = mkIf sqlite "/var/lib/private/${instance}";
      };
    })
  ];

  options.idr.dex = {
    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix {};
      defaultText = lib.literalMD "`pkgs.dex-oidc` with upstream's fixes for refresh tokens";
      description = "Dex package to run.";
    };
    port = mkOption {
      type = types.port;
      default = 5556;
      description = "HTTP port of Dex in the service's private namespace.";
    };
    telemetryPort = mkOption {
      type = types.port;
      default = 5558;
      description = "Loopback port of Dex's metrics and health checks.";
    };
    settings = mkOption {
      type = types.submodule {
        freeformType = types.lazyAttrsOf json;
        options.issuer = mkOption {
          type = types.strMatching "https?://[^/?#@]+(/[^?#]*)?";
          example = "https://auth.example.com";
          description = "Public URL of Dex, which every token carries. Applications configure exactly this text.";
        };
      };
      description = ''
        Dex configuration as YAML attributes. A secret can take the place of
        any string. Settings that name a file, such as a connector's `rootCA`
        or `serviceAccountFilePath`, receive the secret's path. Dollar signs
        are literal. Lists of connectors, clients and authenticators merge by
        `id`, and passwords by `email`. Without `storage`, Dex keeps an SQLite
        database in the service's data directory.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Dex ${unit} a private network namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = lib.all (value: isSecret value || lib.elem value [null ""]) (valuesAt secretKeys settings);
        message = "Give Dex ${unit} the values of these settings as secrets, such as those of idr.secrets: ${lib.concatStringsSep ", " secretKeys}.";
      }
      {
        assertion = !sqlite || dataDir != null;
        message = "Set idr.dataDirs.default.path for the SQLite database of Dex ${unit}, or use another settings.storage.";
      }
      {
        assertion = !(mesh.enable && mesh.rolling.enable) || !lib.elem storage ["memory" "sqlite3"];
        message = "Replicas of Dex ${unit} need shared storage for rolling restarts, such as PostgreSQL in settings.storage.";
      }
    ];

    idr.dex.settings = {
      web.http = "[::]:${toString cfg.port}";
      telemetry.http = "[::1]:${toString cfg.telemetryPort}";
      storage = mkDefault {
        type = "sqlite3";
        config.file = "/var/lib/${instance}/dex.db";
      };
    };
    idr.secrets-used = rendered.secrets ++ files;
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ map (secret: secret.restartTarget) files);
    idr.mesh.healthChecks.ready = mkIf mesh.enable {
      http = {
        port = cfg.telemetryPort;
        path = "/healthz/ready";
      };
    };

    process.argv = [(lib.getExe cfg.package) "serve" file];
    systemd.service = {
      description = "Dex ${unit}";
      environment = {
        # Dex would replace $NAME inside secrets.
        DEX_EXPAND_ENV = mkDefault "false";
        DEX_SESSIONS_ENABLED = mkIf ((settings.sessions or null) != null || (settings.mfa or null) != null) (mkDefault "true");
      };
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        UMask = "0077";
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        StateDirectory = mkIf sqlite instance;
        StateDirectoryMode = "0700";
        WorkingDirectory =
          if sqlite
          then "/var/lib/${instance}"
          else "/run/${instance}";
        LoadCredential = rendered.credentials ++ map (secret: "${credential secret}:${toString secret.path}") files;
        ExecStartPre = [(rendered.render file)];
        ExecStartPost = [(top.idr-lib.waitForHttp pkgs "Dex" health)];
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        RestartSec = 5;
        # Dex ends with 2 on SIGTERM. A failed start, which also ends with 2,
        # still fails in ExecStartPost.
        SuccessExitStatus = 2;
        # Dex opens its connectors one after another, and each may wait for an
        # unreachable provider.
        TimeoutStartSec = mkDefault 300;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
  };
}
