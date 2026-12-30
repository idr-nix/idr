top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  instance = "dnsdist-${top.idr-lib.shortHash 16 unit}";
  file = "/run/${instance}/dnsdist.yml";
  cfg = config.idr.dnsdist;
  inherit (cfg) settings;
  inherit (settings) webserver;
  statsAuth = webserver.stats_require_authentication or (!config.idr.telemetry.collecting || webserver ? api_key || webserver ? password);
  binds = map (b:
    b
    // lib.optionalAttrs (lib.elem (protocol b) ["dot" "doh"]) {
      tls = {minimum_version = "tls1.2";} // (b.tls or {});
    }) (settings.binds or []);
  binary = lib.getExe cfg.package;
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  protocol = bind: lib.toLower (bind.protocol or "Do53");
  frontends = {
    do53.port = 53;
    dnscrypt = {
      port = 443;
      feature = "dnscrypt";
    };
    dot = {
      port = 853;
      feature = "dns-over-tls";
      api = "TLS";
    };
    doh = {
      port = 443;
      feature = "dns-over-https(nghttp2)";
      api = "DOH";
    };
    doq = {
      port = 853;
      feature = "dns-over-quic";
      api = "DOQ";
    };
    doh3 = {
      port = 443;
      feature = "dns-over-http3";
      api = "DOH3";
    };
  };
  frontend = bind: frontends.${protocol bind} or {};
  tls = lib.filter (b: (frontend b) ? api) binds;
  certificates = bind: bind.tls.certificates or [];
  validPair = pair:
    pair ? certificate
    && (
      if (pair.key or "") == ""
      then isSecret pair.certificate
      else isSecret pair.key
    )
    && ((pair.password or "") == "" || isSecret pair.password);

  # Frontends reopen these paths on reload. Pass the names of live files,
  # whereas the other settings and credentials stay fixed at process start.
  paths = [
    ["binds" "tls" "certificates" "certificate"]
    ["binds" "tls" "certificates" "key"]
    ["binds" "tls" "ticket_key_file"]
    ["binds" "tls" "ocsp_response_files"]
  ];
  walk = path: value: let
    file = lib.elem path paths;
    startup = lib.elem path [
      ["binds" "dnscrypt" "certificates" "certificate"]
      ["binds" "dnscrypt" "certificates" "key"]
      ["backends" "tls" "ca_store"]
    ];
    collect = entries: {
      reload = lib.concatMap (e: e.reload) entries;
      restart = lib.concatMap (e: e.restart) entries;
    };
  in
    if isSecret value
    then {
      setting =
        if file || startup
        then value.path
        else value;
      reload = lib.optional file value;
      restart = lib.optional startup value;
    }
    else if lib.isAttrs value && !(value ? outPath)
    then let
      entries = lib.mapAttrs (key: walk (path ++ [key])) value;
    in
      collect (lib.attrValues entries) // {setting = lib.mapAttrs (_: entry: entry.setting) entries;}
    else if lib.isList value
    then let
      entries = map (walk path) value;
    in
      collect entries // {setting = map (entry: entry.setting) entries;}
    else {
      setting = value;
      reload = [];
      restart = [];
    };
  mapped = walk [] (settings
    // {
      inherit binds;
      webserver = webserver // {stats_require_authentication = statsAuth;};
    });
  live = lib.unique mapped.reload;
  files = lib.unique (live ++ mapped.restart);
  console = settings.console or {};
  control = live != [] || (console.listen_address or "") != "";
  prepared =
    mapped.setting
    // lib.optionalAttrs control {
      console =
        {
          listen_address = "127.0.0.1:5199";
          key = top.idr-lib.secretFrom "svc-${unit}--dnsdist-control" {exec = "${lib.getExe pkgs.openssl} rand -base64 32";};
        }
        // console;
    };
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = prepared;
  };
  # dnsdist silently skips unavailable listeners during --check-config.
  # It selects the YAML parser only for the .yml suffix.
  features =
    ["yaml" "systemd"]
    ++ lib.optional control "libsodium"
    ++ lib.unique
    (lib.concatMap (b: lib.optional ((frontend b) ? feature) (frontend b).feature) binds);
  checked = pkgs.runCommand "${instance}-checked" {} ''
    ${binary} --version | grep '^Enabled features:' > features
    ${lib.concatMapStringsSep "\n" (name: ''
        grep -Fq '${name}' features || { echo 'dnsdist lacks ${name}' >&2; exit 1; }
      '')
      features}
    ln -s ${rendered.placeholders} dnsdist.yml
    ${binary} --check-config --config "$PWD/dnsdist.yml"
    touch "$out"
  '';

  # reloadAllCertificates suppresses errors for individual binds, and the
  # command client exits successfully even for an error from the server.
  refresh =
    lib.concatMapStrings (name: "for i=0,get${name}FrontendCount()-1 do get${name}Frontend(i):reloadCertificates() end; ")
    (lib.unique (map (b: (frontend b).api) tls));
  reload = pkgs.writers.writeNu "dnsdist-reload" ''
    let result = ^${binary} -C ${file} -e '${refresh}return "OK"' | complete
    if $result.exit_code != 0 or ($result.stdout | str trim) != "OK" {
      error make --unspanned {msg: "dnsdist failed to load its certificates. Check the listener credentials and service journal."}
    }
  '';

  listener = defaultPort: addr: let
    parts = builtins.match "([0-9.]+|[[][a-fA-F0-9:]+[]]):([0-9]+)" addr;
  in
    if parts == null
    then {
      address = addr;
      port = defaultPort;
    }
    else {
      address = lib.removePrefix "[" (lib.removeSuffix "]" (lib.head parts));
      port = lib.toIntBase10 (lib.last parts);
    };
  dns = lib.concatMap (bind: [(listener ((frontend bind).port or 0) bind.listen_address)] ++ map (listener 0) (bind.additional_addresses or [])) binds;
  web = map (listener 0) webserver.listen_addresses;
  admin = web ++ lib.optional control (listener 5199 prepared.console.listen_address);
  listeners = dns ++ admin;
  privileged = lib.any (l: l.port < 1024) listeners;
  affinity = lib.any (b: (b.cpus or "") != "") (binds ++ (settings.backends or []));
  local = address: address == "::1" || (lib.hasPrefix "127." address && top.idr-lib.isIPv4 address);
  overlaps = a: b:
    a.port
    == b.port
    && (a.address
      == b.address
      || b.address
      == (
        if a.address == "::1"
        then "::"
        else "0.0.0.0"
      ));
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./telemetry.nix {web = lib.optionals (!statsAuth) web;})
  ];

  options.idr.dnsdist = {
    package = lib.mkPackageOption pkgs "dnsdist" {};
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        Native dnsdist YAML configuration. Set binds and backends explicitly.
        The DNS ACL defaults to loopback. Use runtime secrets for TLS keys,
        passwords and API keys. An encrypted frontend's certificate and key
        files reload through an authenticated console on loopback.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give dnsdist ${unit} a mesh ID or join a private network namespace.";
      }
      {
        # Empty ACLs leave dnsdist's built-in private ranges active. Empty
        # binds add a plain DNS listener even with no frontend declared.
        assertion =
          lib.isList settings.acl
          && settings.acl != []
          && lib.all lib.isString settings.acl
          && binds != []
          && lib.all (b: frontends ? ${protocol b} && (b.threads or 1) > 0 && (b.doh.provider or "nghttp2") == "nghttp2") binds;
        message = "Set at least one dnsdist bind on ${unit}, with a supported protocol and positive thread count. Keep settings.acl nonempty.";
      }
      {
        assertion = lib.all (b: (b.threads or 1) == 1 || (b.reuseport or false)) binds;
        message = "Set reuseport = true on each dnsdist ${unit} bind with several listening threads.";
      }
      {
        assertion = lib.all (b: certificates b != [] && lib.all validPair (certificates b) && !(b.tls.ignore_configuration_errors or false)) tls;
        message = "Give each encrypted dnsdist bind on ${unit} a TLS certificate and runtime key secret, or a single PKCS12 secret. Keep TLS configuration errors fatal.";
      }
      {
        assertion =
          lib.all (value: value == "" || isSecret value) [(webserver.api_key or "") (webserver.password or "")]
          && (!(console ? key) || isSecret console.key)
          && lib.all (b: lib.all (pair: isSecret pair.key) (b.dnscrypt.certificates or [])) binds;
        message = "Use runtime secrets for dnsdist ${unit}'s web password, API key, console key and DNSCrypt private keys.";
      }
      {
        assertion =
          lib.all (l: local l.address) admin
          && lib.allUnique admin
          && lib.all (l: l.port > 0 && l.port <= 65535) listeners
          && !lib.any (l: lib.any (overlaps l) dns) admin;
        message = "Give dnsdist ${unit} valid ports and separate loopback addresses for its webserver and console. Include ports on additional_addresses and webserver.listen_addresses.";
      }
    ];
    idr.dnsdist.settings = {
      acl = mkDefault ["127.0.0.0/8" "::1/128"];
      security_polling.suffix = mkDefault "";
      webserver.listen_addresses = mkDefault (lib.optional config.idr.telemetry.collecting "127.0.0.1:8083");
    };
    idr.secrets-used = files ++ rendered.secrets;
    idr.secrets-reloads = mkIf (live != []) (lib.unique (map (s: s.reloadTarget) live));
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ map (s: s.restartTarget) mapped.restart);

    process.argv = [binary "--supervised" "--disable-syslog" "--config" file];
    systemd.service = {
      description = "dnsdist DNS gateway ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) checked;
      serviceConfig = {
        Type = "notify";
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        LimitNOFILE = mkDefault 65536;
        UMask = "0077";
        SupplementaryGroups = lib.unique (map (s: s.group) files);
        AmbientCapabilities = lib.optional privileged "CAP_NET_BIND_SERVICE";
        # dnsdist drops its bind capability with capset after opening the
        # listeners. CPU pinning uses sched_setaffinity from @resources.
        SystemCallFilter = config.idr.preset.systemCallFilter ++ lib.optional (!affinity) "~@resources" ++ lib.optional privileged "capset";
        LoadCredential = rendered.credentials;
        ExecStartPre = [(rendered.render file)];
        ExecReload = mkIf (live != []) [reload];
      };
    };
  };
}
