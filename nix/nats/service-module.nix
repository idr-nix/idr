top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret mapSettingsSecrets;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.nats;
  inherit (config.idr) mesh;
  inherit (cfg) cluster;
  unit = config.systemd.unitName;
  instance = "nats-${unit}";
  state = "/var/lib/${instance}";
  runtime = "/run/${instance}";
  server = lib.getExe' cfg.package "nats-server";
  monitor = "127.0.0.1:${toString cfg.monitoringPort}";
  ports = [cfg.port cfg.monitoringPort] ++ lib.optional cluster.enable cluster.port;
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;

  lower = attrs: let
    present = lib.filterAttrs (_: v: v != null) attrs;
  in
    if lib.allUnique (map lib.toLower (lib.attrNames present))
    then lib.mapAttrs' (name: lib.nameValuePair (lib.toLower name)) present
    else throw "NATS service ${unit} has duplicate setting names differing only in case.";
  native = cfg.clientsSettings;
  js = native.jetstream or false;
  enabled = value:
    value
    == true
    || (lib.isString value && lib.elem (lib.toLower value) ["enable" "enabled"])
    || (lib.isAttrs value && ((lower value).enabled or ((lower value).enable or true)));
  jetstream = enabled js;
  managed = cluster.enable && mesh.enable;
  discovery =
    if managed
    then {
      inherit state jetstream;
      inherit (mesh) id;
      inherit (cfg) port monitoringPort;
      routePort = cluster.port;
    }
    else null;
  settings =
    lib.optionalAttrs (!(native ? net)) {host = "::";}
    # A server with only the system account invents an anonymous user
    # unless it saw an authorization block.
    // lib.optionalAttrs (!cfg.allowAnonymous && !operator && accounts ? ${system}) {
      authorization = {};
    }
    // native
    // {
      inherit (cfg) port;
      http = monitor;
    }
    // lib.optionalAttrs jetstream {store_dir = state;}
    // lib.optionalAttrs managed {
      cluster =
        {
          name = mesh.id;
          no_advertise = true;
        }
        // lower (native.cluster or {});
    };

  accounts =
    if lib.isAttrs (native.accounts or {})
    then lib.mapAttrs (_: lower) (lib.filterAttrs (_: v: v != null) (native.accounts or {}))
    else lib.genAttrs native.accounts (_: {});
  operator = lib.any (field: native ? ${field} && native.${field} != []) ["operator" "operators" "roots" "root" "root_operators" "root_operator" "trusted" "trusted_keys"];
  resolver = native.resolver or (native.account_resolver or (native.accounts_resolver or null));
  persistentResolver = lib.isAttrs resolver && lib.elem (lib.toLower (resolver.type or "")) ["full" "cache"];
  system = native.system_account or (native.system or "$SYS");
  # Without other accounts the server gives JetStream to the global account.
  durable = lib.optionalAttrs jetstream {
    version = 1;
    inherit operator system;
    accounts =
      if !operator && removeAttrs accounts [system] == {}
      then ["$G"]
      else lib.attrNames (lib.filterAttrs (_: account: enabled (account.jetstream or false)) accounts);
  };
  auth = lower (native.authorization or {});
  tls = lower (native.tls or {});
  hasUsers = scope: (scope.users or []) != [];
  authenticated =
    operator
    || (auth.user or (auth.username or "")) != ""
    || auth ? token
    || hasUsers auth
    || lib.any hasUsers (lib.attrValues accounts)
    || (tls.verify or false) == true
    || (tls.verify_and_map or false) == true;

  # NATS compares its parsed options on reload. Keep listeners, operator
  # identity and JetStream storage settings in the restart trigger.
  reloadable = [
    "accounts"
    "authorization"
    "tls"
    "server_tags"
    "server_metadata"
    "client_advertise"
    "debug"
    "trace"
    "trace_verbose"
    "trace_headers"
    "logtime"
    "logtime_utc"
    "max_connections"
    "max_conn"
    "max_control_line"
    "max_payload"
    "ping_interval"
    "ping_max"
    "write_deadline"
    "max_traced_msg_len"
    "mappings"
    "maps"
    "connect_error_reports"
    "reconnect_error_reports"
  ];
  startupAuth = lib.filterAttrs (key: _: lib.elem key ["auth_callout" "auth_hook" "proxy_required"]) auth;
  startupTls = lib.filterAttrs (key: _: lib.elem key ["verify_and_map" "connection_rate_limit"]) tls;
  startup =
    removeAttrs settings reloadable
    // lib.optionalAttrs (startupAuth != {}) {authorization = startupAuth;}
    // lib.optionalAttrs (startupTls != {}) {tls = startupTls;}
    // lib.optionalAttrs (settings ? cluster) {
      cluster = removeAttrs settings.cluster ["routes" "permissions" "tls" "compression"];
    };

  secretsIn = settings:
    (top.idr-lib.secretSettings {
      inherit pkgs settings;
      name = "nats";
    }).secrets;
  secrets = secretsIn settings;
  restart = secretsIn startup;
  fixedSecrets = parent: value:
    if isSecret value
    then []
    else if lib.isList value
    then lib.concatMap (fixedSecrets parent) value
    else if lib.isAttrs value && !(value ? outPath)
    then
      lib.concatMap (key: let
        field = lib.toLower key;
        sensitive =
          (lib.elem parent ["users" "authorization" "authentication" "remotes"] && lib.elem field ["password" "pass" "token"])
          || (parent == "jetstream" && lib.elem field ["key" "ek" "encryption_key" "prev_key" "prev_ek" "prev_encryption_key"])
          || (parent == "tpm" && lib.elem field ["encryption_password" "srk_password"]);
      in
        if sensitive
        then [value.${key}]
        else fixedSecrets field value.${key}) (lib.attrNames value)
    else [];
  fixed = fixedSecrets "" cfg.settings;

  configure = pkgs.writers.writeNu "nats-configure" (
    builtins.readFile ./cluster.nu + builtins.readFile ./configure.nu
  );
  template = pkgs.writeTextFile {
    name = "nats-template.json";
    text = builtins.toJSON {
      inherit state runtime durable;
      settings = mapSettingsSecrets (secret: {"@idr-secret@" = secret.path;}) settings;
      cluster = discovery;
      sync = lib.getExe' pkgs.coreutils "sync";
    };
    # The parser loads the machine's operator JWT and resolver store. For
    # ordinary TLS it can already check the settings against a dummy pair.
    checkPhase = lib.optionalString (!operator && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${lib.getExe' pkgs.openssl "openssl"} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
        -nodes -subj /CN=nats.test -keyout check.key -out check.crt
      ${configure} validate "$target" ${server}
    '';
  };
  deployed = config.configData."nats.json".path;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (top.idr-lib.blockSecretRotation "Native passwords, tokens and JetStream encryption keys on NATS ${unit} require a coordinated change. For overlapping logins use clients.<name>.rotation." fixed)
    (lib.modules.importApply ./clients.nix {inherit top lower;})
    (lib.modules.importApply ./cluster.nix {
      inherit top jetstream state runtime lower;
      settings = native;
      monitor = "http://${monitor}";
    })
    (lib.modules.importApply ./provision.nix {inherit top jetstream;})
    (lib.modules.importApply ./telemetry.nix {inherit top jetstream;})
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.nats = {
    package = lib.mkPackageOption pkgs "nats-server" {};
    allowAnonymous = lib.mkEnableOption "NATS configurations without authentication, including after the last user is removed";
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 4222;
      description = "TCP port for NATS clients.";
    };
    monitoringPort = mkOption {
      type = types.ints.between 1 65535;
      default = 8222;
      description = "Local HTTP port on 127.0.0.1 for health checks, reload confirmation and monitoring.";
    };
    settings = mkOption {
      type = types.attrsOf json;
      default = {};
      example = lib.literalExpression ''
        {
          jetstream = {max_file_store = "10G";};
          accounts.orders = {
            jetstream = true;
            users = [{user = "worker"; password = {sopsFile = ./orders.enc.json; key = "password"; generate.password = {}; rotate = null;};}];
          };
        }
      '';
      description = ''
        NATS server configuration. Use native fields such as authorization,
        accounts, jetstream, leafnodes and tls. A secret supplies the path
        of its file for *_file, creds and credentials, or its contents
        otherwise. Lists concatenate. IDR sets the client and monitoring
        ports and the JetStream storage directory.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "NATS service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = !(cluster.enable || jetstream || persistentResolver) || (config.idr.dataDirs.default.path or null) != null;
        message = "Give NATS service ${unit} its own persistent idr.dataDirs.default.path for clustered, JetStream or resolver state.";
      }
      {
        assertion = lib.allUnique (ports ++ lib.optional config.idr.telemetry.collecting cfg.exporterPort);
        message = "NATS service ${unit} needs distinct client, monitoring, cluster and exporter ports.";
      }
      {
        assertion =
          !lib.any (key: native ? ${key}) ["listen" "port" "http" "http_port" "https" "https_port" "monitor_port" "http_base_path" "store_dir" "storedir"]
          && !(lib.isAttrs js && lib.any (key: lower js ? ${key}) ["store" "store_dir" "storedir"]);
        message = "NATS service ${unit} manages the client port, HTTP monitoring listener and store_dir. Set idr.nats.port, idr.nats.monitoringPort and idr.dataDirs.default.path instead.";
      }
      {
        assertion = cfg.allowAnonymous || authenticated;
        message = "NATS service ${unit} needs client users or authentication in settings. Set idr.nats.allowAnonymous = true only to permit unauthenticated access.";
      }
      {
        assertion = lib.all isSecret fixed;
        message = "Use secret references for passwords, tokens and JetStream encryption keys in NATS service ${unit}.";
      }
    ];
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) restart);
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) (lib.subtractLists restart secrets));
    idr.mesh.healthChecks.ready.http = lib.mkIf (mesh.enable && !(cluster.enable && jetstream)) {
      host = "127.0.0.1";
      port = cfg.monitoringPort;
      path = "/healthz";
    };

    configData."nats.json".source = template;
    process.argv = [server "-c" "${runtime}/server.conf"];
    systemd.service = {
      description = "NATS server ${unit}";
      reloadTriggers = [template];
      restartTriggers = [(builtins.toJSON discovery) (builtins.toJSON (mapSettingsSecrets (secret: secret.path) startup))];
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
        RuntimeDirectory = [instance];
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
        AmbientCapabilities = lib.optional (lib.any (port: port < 1024) ports) "CAP_NET_BIND_SERVICE";
        LimitNOFILE = lib.mkDefault 1048576;
        ExecStartPre = lib.mkAfter ["${configure} start ${deployed} ${server}"];
        ExecStartPost = top.idr-lib.waitForHttp pkgs "NATS" "http://${monitor}/varz";
        ExecReload = ["${configure} reload ${deployed} ${server} $MAINPID"];
        RestartSec = 2;
        TimeoutStopSec = lib.mkDefault "2min";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
  };
}
