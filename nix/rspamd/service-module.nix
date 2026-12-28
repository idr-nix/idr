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
  unit = config.systemd.unitName;
  instance = "rspamd-${unit}";
  runtime = "/run/${instance}";
  cfg = config.idr.rspamd;
  state = "/var/lib/${instance}";
  rspamadm = lib.getExe' cfg.package "rspamadm";
  mainConfig = "${cfg.package}/etc/rspamd/rspamd.conf";
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;

  loopback = port: ["127.0.0.1:${toString port}" "[::1]:${toString port}"];
  # A wildcard also survives a change of the mesh address.
  wildcard = port: "*:${toString port}";
  controller = (cfg.local."worker-controller.inc" or {}) // (cfg.override."worker-controller.inc" or {});
  # Rspamd's stock password is public.
  controllerOpen = controller.bind_socket or null == wildcard cfg.controllerPort && isSecret (controller.password or null);
  managed = {
    "options.inc".control_socket = "${runtime}/rspamd.sock mode=0600";
    "worker-normal.inc" = {
      bind_socket =
        if mesh.enable
        then [(wildcard cfg.port)]
        else loopback cfg.port;
      allow_file_and_shm_inputs = false;
    };
    "worker-controller.inc" = {
      bind_socket =
        if controllerOpen
        then [(wildcard cfg.controllerPort)]
        else loopback cfg.controllerPort;
      allow_file_and_shm_inputs = false;
    };
    "worker-proxy.inc".allow_file_and_shm_inputs = false;
  };
  conflicts = lib.remove "worker-controller.inc bind_socket" (lib.concatLists (lib.mapAttrsToList (file: settings:
    map (key: "${file} ${key}") (lib.filter
      (key: (cfg.local.${file} or {}) ? ${key} || (cfg.override.${file} or {}) ? ${key})
      (lib.attrNames settings)))
  managed));

  takesPath = field: lib.elem field ["path" "ssl_ca" "ssl_cert" "ssl_key"] || lib.hasSuffix "_path" field || lib.hasSuffix "_file" field;
  walk = field: value:
    if isSecret value
    then
      if takesPath field
      then toString value.path
      else {"@idr-secret@" = toString value.path;}
    else if lib.isAttrs value && !(value ? outPath)
    then lib.mapAttrs walk (lib.filterAttrs (_: inner: inner != null) value)
    else if lib.isList value
    then map (walk field) value
    else value;
  found = value:
    if isSecret value
    then [value]
    else if lib.isAttrs value && !(value ? outPath)
    then lib.concatMap found (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap found value
    else [];
  secrets = lib.unique (found [cfg.local cfg.override]);

  plain = name: builtins.match "[A-Za-z0-9_][A-Za-z0-9_.-]*" name != null;
  files = convert:
    builtins.toJSON {
      "local.d" = convert cfg.local;
      "override.d" = lib.recursiveUpdate (convert cfg.override) managed;
      inherit (cfg) files;
    };
  variables = {
    configDir,
    stateDir,
    runDir,
  }: [
    "--var=LOCAL_CONFDIR=${configDir}"
    "--var=DBDIR=${stateDir}"
    "--var=RUNDIR=${runDir}"
  ];
  renderer = pkgs.writers.writeNu "rspamd-render" (builtins.readFile ./render.nu);
  placeholders = pkgs.writeText "rspamd-placeholders.json" (files (top.idr-lib.mapSettingsSecrets (_: "secret")));
  template = pkgs.writeTextFile {
    name = "rspamd.json";
    text = files (walk "");
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      export HOME="$PWD"
      mkdir state
      ${renderer} ${placeholders} "$PWD/config"
      ${rspamadm} --var=LOCAL_CONFDIR="$PWD/config" --var=DBDIR="$PWD/state" --var=RUNDIR="$PWD/state" \
        configtest --config ${mainConfig}
    '';
  };
  render = directory: "${renderer} ${config.configData."rspamd.json".path} ${runtime}/${directory}";
  # Rspamd's errors can quote settings, including secrets. Checking before Rspamd
  # reads the configuration keeps them out of the journal.
  check = directory:
    pkgs.writers.writeNu "rspamd-check-${directory}" ''
      let result = ^${rspamadm} ${lib.escapeShellArgs (variables {
        configDir = "${runtime}/${directory}";
        stateDir = "/tmp";
        runDir = "/tmp";
      })} configtest --quiet --config ${mainConfig} | complete
      if $result.exit_code != 0 {
        error make {msg: "Rspamd rejected the runtime configuration. Check the values of its secrets."}
      }
    '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    ({options, ...}: {
      config = lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories.default = "/var/lib/private/${instance}";
      };
    })
  ];

  options.idr.rspamd = {
    package = lib.mkPackageOption pkgs "rspamd" {};
    port = mkOption {
      type = types.port;
      default = 11333;
      description = ''
        HTTP port of the scanner. It listens on all addresses of a mesh
        workload's namespace, and otherwise on loopback only.
      '';
    };
    controllerPort = mkOption {
      type = types.port;
      default = 11334;
      description = ''
        Port of the controller. It listens on loopback only, where every
        process in the network namespace has administrative access to it. To
        open it to mesh peers, set bind_socket in worker-controller.inc to
        `*:<controllerPort>` and password to a secret, and grant the peers
        the port with `idr.mesh.peers.<id>.inbound`.
      '';
    };
    local = mkOption {
      type = types.lazyAttrsOf (types.lazyAttrsOf json);
      default = {};
      example = {
        "redis.conf".servers = "redis.example:6379";
        "actions.conf".reject = 20;
      };
      description = ''
        Files of Rspamd's local.d, which merge with its stock configuration.
        Write durations as seconds and sizes as bytes. Rspamd expands its
        variables and templates in strings, but not in secrets. A secret
        supplies its content, or its file path in a field named path, ssl_ca,
        ssl_cert or ssl_key or ending in _path or _file. The proxy worker and
        the modules fuzzy_check, rbl and asn, which query external providers,
        are disabled by default.
      '';
    };
    override = mkOption {
      type = types.lazyAttrsOf (types.lazyAttrsOf json);
      default = {};
      description = ''
        Files of Rspamd's override.d, which replace stock and local settings.
        Values take the same form as in idr.rspamd.local.
      '';
    };
    files = mkOption {
      type = types.attrsOf types.path;
      default = {};
      example = lib.literalExpression ''{"lua.local.d/partners.lua" = ./partners.lua;}'';
      description = ''
        Other files of Rspamd's local configuration directory by their path
        in it, such as rspamd.local.lua, rspamd.conf.local or files in
        lua.local.d and plugins.d. They enter the Nix store.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Rspamd ${unit} a private network namespace using idr.mesh.id or idr.network.join.";
      }
      {
        assertion = (config.idr.dataDirs.default.path or null) != null;
        message = "Preserve the state of Rspamd ${unit} with idr.dataDirs.default.path.";
      }
      {
        assertion = cfg.port != cfg.controllerPort;
        message = "Give the scanner and the controller of Rspamd ${unit} separate ports.";
      }
      {
        assertion = conflicts == [];
        message = "Rspamd ${unit} manages these settings itself: ${lib.concatStringsSep ", " conflicts}.";
      }
      {
        assertion = !(controller ? bind_socket) || controllerOpen;
        message = "To open the controller of Rspamd ${unit}, set its bind_socket to \"${wildcard cfg.controllerPort}\" and its password to a secret.";
      }
      {
        assertion = lib.all plain (lib.attrNames cfg.local ++ lib.attrNames cfg.override);
        message = "Use plain file names in idr.rspamd.local and idr.rspamd.override of ${unit}.";
      }
      {
        assertion = lib.all (name: let
          path = lib.splitString "/" name;
        in
          lib.all plain path && !lib.elem (lib.head path) ["local.d" "override.d"]) (lib.attrNames cfg.files);
        message = "Use relative paths in idr.rspamd.files of ${unit}, and idr.rspamd.local and idr.rspamd.override for local.d and override.d.";
      }
    ];
    idr.rspamd.local = {
      "logging.inc".type = mkDefault "console";
      # Otherwise a scan that runs out of time ends in its partial verdict.
      "options.inc".soft_reject_on_timeout = mkDefault true;
      "worker-proxy.inc".enabled = mkDefault false;
      # These send data about messages to external providers.
      "asn.conf".enabled = mkDefault false;
      "fuzzy_check.conf".enabled = mkDefault false;
      "rbl.conf".enabled = mkDefault false;
    };
    idr.secrets-used = secrets;
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) secrets);
    idr.mesh.healthChecks.rspamd.http = mkIf mesh.enable {
      inherit (cfg) port;
      path = "/ping";
    };
    configData."rspamd.json".source = template;
    process.argv =
      [(lib.getExe' cfg.package "rspamd") "--no-fork" "--config=${mainConfig}"]
      ++ variables {
        configDir = "${runtime}/config";
        stateDir = state;
        runDir = runtime;
      };
    systemd.service = {
      description = "Rspamd ${unit}";
      reloadTriggers = [template];
      restartTriggers = [(builtins.toJSON managed)];
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = [instance];
        RuntimeDirectoryMode = "0700";
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        UMask = "0077";
        SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
        AmbientCapabilities = lib.optional (cfg.port < 1024 || cfg.controllerPort < 1024) "CAP_NET_BIND_SERVICE";
        # LuaJIT and PCRE2 compile at runtime.
        MemoryDenyWriteExecute = false;
        ExecStartPre = [(render "config")] ++ lib.optional (secrets != []) "${check "config"}";
        ExecStartPost = [(top.idr-lib.waitForHttp pkgs "Rspamd" "http://127.0.0.1:${toString cfg.port}/ping")];
        ExecReload = [
          (render "next")
          "${check "next"}"
          "${pkgs.coreutils}/bin/mv --exchange --no-target-directory ${runtime}/next ${runtime}/config"
          "${pkgs.coreutils}/bin/kill -HUP $MAINPID"
          # After the exchange, this holds the previous secrets.
          "${pkgs.coreutils}/bin/rm --recursive --force ${runtime}/next"
        ];
        LimitNOFILE = mkDefault 1048576;
        RestartSec = 5;
      };
    };
  };
}
