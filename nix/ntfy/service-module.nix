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
  cfg = config.idr.ntfy;
  unit = config.systemd.unitName;
  instance = "ntfy-${unit}";
  runtime = "/run/${instance}";
  file = "${runtime}/server.yml";
  binary = lib.getExe cfg.package;
  atom = types.either types.str top.idr-lib.types.settingsSecret;
  settings = lib.filterAttrs (_: value: value != null) cfg.settings;

  # ntfy reopens only its log levels on SIGHUP.
  logging =
    lib.intersectAttrs {
      log-level = null;
      log-level-overrides = null;
    }
    settings;
  startup = removeAttrs settings (lib.attrNames logging);
  files = lib.filterAttrs (key: value:
    lib.elem key ["cert-file" "key-file" "firebase-key-file"] && isSecret value)
  settings;
  render = settings:
    top.idr-lib.secretSettings {
      inherit pkgs settings;
      name = instance;
    };
  rendered = render (startup
    // lib.mapAttrs (_: secret: secret.path) files
    // {
      auth-users = (startup.auth-users or []) ++ cfg.userLines;
    });
  secrets = rendered.secrets ++ lib.attrValues files;

  # A stale candidate must not restore old grants at takeover. Compare the
  # credential inputs here: the local bcrypt salts differ between machines.
  auth = render {
    native = lib.filterAttrs (field: _:
      (lib.hasPrefix "auth-" field && field != "auth-file")
      || lib.elem field ["enable-signup" "enable-login" "require-login" "enable-reservations"])
    settings;
    users = lib.mapAttrs (_: user: {inherit (user) role password passwordHash;}) cfg.users;
  };
  authority = pkgs.writers.writeJSON "ntfy-authority.json" {
    check = lib.init mesh.declarations.ntfy.check ++ ["${runtime}/loaded.json"];
    credentials = map (entry: lib.head (lib.splitString ":" entry)) auth.credentials;
  };
  configure = pkgs.writers.writeNu "ntfy-configure" (builtins.readFile ./users.nu + builtins.readFile ./configure.nu);
  logLevels = pkgs.writeTextFile {
    name = "ntfy-log.json";
    text = builtins.toJSON logging;
    # ntfy silently ignores unknown keys in server.yml.
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${configure} validate ${binary} ${lib.escapeShellArgs (lib.attrNames settings)}
    '';
  };
  logFile = config.configData."ntfy-log.json".path;

  # listen-http can have several addresses. Use the first for readiness.
  http = cfg.settings.listen-http;
  plain = lib.isString http && !lib.elem http ["" "-"];
  addresses =
    lib.optionals plain (map lib.trim (lib.splitString "," http))
    ++ lib.filter (addr: addr != "") (map (key: settings.${key} or "") [
      "listen-https"
      "smtp-server-listen"
      "metrics-listen-http"
      "profile-listen-http"
      "experimental-cluster-listen"
    ]);
  listener = address: let
    pair =
      if lib.isString address
      then builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" address
      else null;
    host =
      if pair == null
      then ""
      else lib.head pair;
  in {
    wildcard = lib.elem host ["" "0.0.0.0" "[::]"];
    host =
      if host == "[::]"
      then "::1"
      else if lib.elem host ["" "0.0.0.0"]
      then "127.0.0.1"
      else lib.removePrefix "[" (lib.removeSuffix "]" host);
    port =
      if pair == null
      then 0
      else lib.toIntBase10 (lib.last pair);
  };
  listeners = map listener addresses;
  ready = lib.getAttrs ["host" "port"] (lib.head listeners);
  protected = key: value:
    if lib.elem key ["auth-users" "auth-tokens"]
    then lib.isList value && lib.all isSecret value
    else if
      lib.elem key [
        "experimental-cluster-secret"
        "smtp-sender-pass"
        "stripe-secret-key"
        "stripe-webhook-key"
        "twilio-auth-token"
        "upstream-access-token"
        "web-push-private-key"
      ]
    then isSecret value
    else if lib.elem key ["database-url" "database-replica-urls" "attachment-cache-dir"]
    then lib.all (url: isSecret url || (lib.isString url && builtins.match ".*(://[^/@]*:[^/@]*@|[?&]password=).*" url == null)) (lib.toList value)
    else true;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./http.nix top)
    (lib.modules.importApply ./storage.nix top)
    (lib.modules.importApply ./web-push.nix top)
    (lib.modules.importApply ./users.nix top)
    (lib.modules.importApply ./relay.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "ntfy ${unit} needs coordinated replacement of the cluster secret or Web Push key pair."
      [settings.experimental-cluster-secret or null settings.web-push-private-key or null])
  ];

  options.idr.ntfy = {
    package = lib.mkPackageOption pkgs "ntfy-sh" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8080;
      description = "HTTP port for applications and the ingress in ntfy's private namespace.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf (types.nullOr (types.oneOf [types.bool types.int atom (types.listOf atom)]));
      default = {};
      description = ''
        ntfy server.yml with its hyphenated setting names. Lists concatenate.
        A secret supplies the path of its file for key-file, cert-file and
        firebase-key-file, and its value elsewhere. Give native auth-users
        and auth-tokens entries as individual secrets. HTTP defaults to
        [::] on the service's port. Unmatched permissions default to deny-all.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give ntfy ${unit} a private namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion =
          lib.isString http
          && lib.allUnique addresses
          && lib.all (l:
            l.port
            > 0
            && l.port <= 65535
            && (!l.wildcard || lib.count (other: other.port == l.port) listeners == 1))
          listeners;
        message = "Use distinct ntfy listen addresses with a valid port and bracket IPv6 literals on ${unit}.";
      }
      {
        assertion = lib.isString (settings.auth-default-access or null) && settings.auth-default-access != "";
        message = "Do not clear auth-default-access on ntfy ${unit}. Upstream silently defaults to read-write.";
      }
      {
        assertion = plain || (settings.listen-https or "") != "" || (settings.listen-unix or "") != "";
        message = "Enable at least one ntfy HTTP, HTTPS or Unix listener on ${unit}.";
      }
      {
        assertion = (settings.listen-https or "") == "" || (settings ? key-file && settings ? cert-file);
        message = "Give ntfy ${unit} a key-file and cert-file for HTTPS.";
      }
      {
        assertion = !(settings.enable-signup or false || settings.require-login or false) || settings.enable-login or false;
        message = "Enable login on ntfy ${unit} when requiring login or enabling signup.";
      }
      {
        assertion = lib.all (key: protected key settings.${key}) (lib.attrNames settings) && (render logging).secrets == [];
        message = "Use secret references for ntfy ${unit}'s credentials, including URLs with a password. Log levels must be public settings.";
      }
    ];
    idr.ntfy.settings = {
      listen-http = mkDefault "[::]:${toString cfg.port}";
      auth-default-access = mkDefault "deny-all";
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.mesh = mkIf mesh.enable {
      declarations.ntfy = mkIf mesh.singleton.enable {
        file = auth.placeholders;
        inherit (auth) secrets;
      };
      reloadOnShared = mkIf mesh.singleton.enable (mkDefault false);
      healthChecks.ready = mkIf (plain || (settings.listen-https or "") != "") (
        if plain
        then {http = ready // {path = "/v1/ready";};}
        else {tcp = ready;}
      );
    };
    configData."ntfy-log.json".source = logLevels;
    process.argv =
      [(toString configure) "start" binary file logFile]
      ++ lib.optional mesh.singleton.enable (toString authority);
    systemd.service = {
      description = "ntfy ${unit}";
      reloadTriggers = [logLevels];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        UMask = "0077";
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        LoadCredential = lib.unique (rendered.credentials ++ lib.optionals mesh.singleton.enable auth.credentials);
        SupplementaryGroups = lib.unique (map (s: s.group) (lib.attrValues files));
        ExecStartPre = [(rendered.render file)];
        ExecReload = ["${configure} reload ${file} ${logFile} $MAINPID"];
        AmbientCapabilities = lib.optional (lib.any (l: l.port < 1024) listeners) "CAP_NET_BIND_SERVICE";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        RestartSec = 5;
      };
    };
  };
}
