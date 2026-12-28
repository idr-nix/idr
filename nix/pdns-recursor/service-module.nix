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
  instance = "pdns-recursor-${unit}";
  runtime = "/run/${instance}";
  state = "/var/lib/${instance}";
  cfg = config.idr.pdns-recursor;
  inherit (cfg) settings;
  inherit (settings) incoming webservice;
  server = lib.getExe' cfg.package "pdns_recursor";
  control = lib.getExe' cfg.package "rec_control";
  socket = "--socket-dir=${runtime}";
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  apiDir = (webservice.api_dir or "") != "";
  persistent =
    apiDir
    || (settings.nod.tracking or false)
    || (settings.nod.unique_response_tracking or false);
  fromClients =
    lib.optionals (mesh.enable && mesh.ipv6Prefix != null)
    (lib.mapAttrsToList (_: client:
      top.idr-lib.meshRange {
        inherit (mesh) ipv6Prefix;
        id = client.meshId;
      })
    cfg.clients);

  # The machine computes namespace addresses from enabled units. Do not
  # force these settings while discovering their credential dependencies.
  addresses = ["allow_from" "allow_notify_from" "source_address" "addresses" "forwarders" "local_address"];
  walk = path: value: let
    field =
      if path == []
      then ""
      else lib.last path;
    inline = lib.elem field ["api_key" "password" "secret"];
    collect = entries: lib.concatMap (e: e.secrets) entries;
  in
    if path == ["incoming" "listen"] || lib.elem field addresses
    then {
      setting = top.idr-lib.mapSettingsSecrets (_: throw "Keep the addresses of PowerDNS Recursor ${unit} outside secrets.") value;
      secrets = [];
    }
    else if isSecret value
    then {
      setting =
        if inline
        then {"@idr-secret@" = value.path;}
        else value.path;
      secrets = [{inherit field value;}];
    }
    else if inline && value != null && value != ""
    then throw "Use a secret for PowerDNS Recursor ${unit} setting ${lib.concatStringsSep "." path}."
    else if lib.isAttrs value && !(value ? outPath)
    then let
      entries = lib.mapAttrs (key: walk (path ++ [key])) value;
    in {
      setting = lib.filterAttrs (_: v: v != null) (lib.mapAttrs (_: e: e.setting) entries);
      secrets = collect (lib.attrValues entries);
    }
    else if lib.isList value
    then let
      entries = map (walk path) value;
    in {
      setting = map (e: e.setting) entries;
      secrets = collect entries;
    }
    else {
      setting = value;
      secrets = [];
    };
  mapped = walk [] settings;
  secrets = lib.unique (map (s: s.value) mapped.secrets);
  tsig = map (s: s.value) (lib.filter (s: s.field == "secret") mapped.secrets);
  rendered = mapped.setting;
  # Even --config=check initializes files in api_dir. TSIG needs valid base64.
  placeholders = top.idr-lib.mapSettingsSecrets (_: "c2VjcmV0") settings;
  checked = pkgs.writeText "recursor.yml" (builtins.toJSON (placeholders
    // lib.optionalAttrs apiDir {
      webservice = placeholders.webservice // {api_dir = "api";};
    }));
  template = pkgs.writeTextFile {
    name = "recursor.json";
    text = builtins.toJSON rendered;
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ln -s ${checked} recursor.yml
      ${lib.optionalString apiDir "mkdir api"}
      ${server} --config-dir="$PWD" --config=check
    '';
  };
  render = output: "${pkgs.writers.writeNu "idr-render-settings" (builtins.readFile ../lib/render-settings.nu)} ${config.configData."recursor.json".path} ${runtime}/${output}";
  # Upstream includes invalid TSIG data in its parser error.
  checkKeys = pkgs.writers.writeNu "recursor-check-keys" ''
    def main [server: path, directory: path] {
      let result = ^$server $"--config-dir=($directory)" --config=check | complete
      if $result.exit_code != 0 {
        error make {msg: "PowerDNS Recursor rejected the runtime configuration. Check the base64 TSIG secrets."}
      }
    }
  '';
  reload = pkgs.writers.writeNu "recursor-reload" (builtins.readFile ./reload.nu);
  # Only fields applied by Recursor's YAML zone and ACL readers.
  startup =
    rendered
    // {
      incoming = removeAttrs rendered.incoming [
        "allow_from"
        "allow_from_file"
        "allow_notify_from"
        "allow_notify_from_file"
        "allow_notify_for"
        "allow_notify_for_file"
        "proxy_protocol_from"
        "proxy_protocol_exceptions"
      ];
      recursor = removeAttrs rendered.recursor [
        "auth_zones"
        "forward_zones"
        "forward_zones_recurse"
        "forward_zones_file"
        "export_etc_hosts"
        "serve_rfc1918"
      ];
    };
  reserved = ["chroot" "config_dir" "config_name" "daemon" "setgid" "setuid" "socket_dir" "socket_owner" "socket_group" "write_pid"];
  listener = port: address: let
    parts = builtins.match "([0-9.]+|[[][a-fA-F0-9:]+[]]):([0-9]+)" address;
  in
    if parts == null
    then {inherit port address;}
    else {
      address = lib.removePrefix "[" (lib.removeSuffix "]" (lib.head parts));
      port = lib.toIntBase10 (lib.last parts);
    };
  dns = map (listener incoming.port) incoming.listen;
  http = lib.optionals webservice.webserver (
    if webservice.listen == []
    then [{inherit (webservice) address port;}]
    else lib.concatMap (entry: map (listener 0) entry.addresses) webservice.listen
  );
  conflict = web: d:
    d.port
    == web.port
    && (d.address
      == web.address
      || d.address
      == (
        if web.address == "::1"
        then "::"
        else "0.0.0.0"
      ));
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Give ${unit} a new TSIG identity accepted by the authority before retiring its old identity." tsig)
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.pdns-recursor = {
    package = lib.mkPackageOption pkgs "pdns-recursor" {};
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        PowerDNS Recursor YAML settings. Secrets supply file paths, except for
        webservice.api_key, webservice.password and TSIG secret fields, which
        receive file contents. The web service listens on loopback only.
        The incoming ACL defaults to loopback and the declared mesh clients.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give PowerDNS Recursor ${unit} a private network namespace using idr.mesh.id or idr.network.join.";
      }
      {
        assertion = !lib.any (key: settings.recursor ? ${key}) reserved;
        message = "PowerDNS Recursor ${unit} manages these recursor settings itself: ${lib.concatStringsSep ", " reserved}.";
      }
      {
        assertion = !persistent || (config.idr.dataDirs.default.path or null) != null;
        message = "Preserve the history and API settings of PowerDNS Recursor ${unit} with idr.dataDirs.default.path.";
      }
      {
        assertion = !apiDir || webservice.api_dir != (settings.recursor.include_dir or "");
        message = "PowerDNS Recursor ${unit} needs separate directories for API state and YAML includes.";
      }
      {
        assertion = lib.all (web: lib.elem web.address ["127.0.0.1" "::1"]) http;
        message = "Use loopback listeners for the private PowerDNS Recursor web service on ${unit}.";
      }
      {
        assertion = lib.all (endpoint: (types.ints.between 1 65535).check endpoint.port) (dns ++ http) && !lib.any (web: lib.any (conflict web) dns) http;
        message = "Give PowerDNS Recursor ${unit} valid, separate DNS and HTTP listeners.";
      }
    ];
    idr.pdns-recursor.settings = {
      incoming = {
        listen = mkDefault ["0.0.0.0" "::"];
        port = mkDefault 53;
        allow_from = mkDefault (["127.0.0.0/8" "::1/128"] ++ fromClients);
      };
      outgoing.source_address = mkDefault ["0.0.0.0" "::"];
      dnssec.validation = mkDefault "validate";
      recursor.security_poll_suffix = mkDefault "";
      webservice = {
        webserver = mkDefault config.idr.telemetry.collecting;
        address = mkDefault "127.0.0.1";
        port = mkDefault 8082;
        listen = mkDefault [];
      };
      nod = {
        history_dir = mkDefault state;
        unique_response_history_dir = mkDefault state;
      };
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.mesh.healthChecks.recursor.exec = mkIf mesh.enable [control socket "ping"];
    configData."recursor.json".source = template;
    process.argv = [server "--config-dir=${runtime}" socket "--daemon=no" "--write-pid=no" "--disable-syslog" "--log-timestamp=no"];
    systemd.service = {
      description = "PowerDNS Recursor ${unit}";
      reloadTriggers = [template];
      restartTriggers = [(builtins.toJSON startup)];
      serviceConfig = {
        Type = "notify";
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        StateDirectory = mkIf persistent instance;
        StateDirectoryMode = "0700";
        UMask = "0077";
        SupplementaryGroups = lib.unique (map (s: s.group) secrets);
        AmbientCapabilities = lib.optional (lib.any (endpoint: endpoint.port < 1024) (dns ++ http)) "CAP_NET_BIND_SERVICE";
        ExecStartPre = [(render "recursor.yml")] ++ lib.optional (tsig != []) "${checkKeys} ${server} ${runtime}";
        ExecReload = [(render "next") "${reload} ${runtime} ${control}"];
        ExecStop = "${control} ${socket} quit-nicely";
        LimitNOFILE = mkDefault 16384;
        RestartSec = 5;
      };
    };
  };
}
