# Grafana's grafana.ini and data sources' file are in
# the store: a secret is a `$__file{}` reference to one of the unit's
# credentials, or the credential's path where Grafana takes a file, which
# Grafana reads when it starts. A unit of the workload, the provisioner,
# applies folders, dashboards, alerting resources, plugin settings and
# correlations through Grafana's API, while the replicas follow its
# declaration.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.grafana;
  mesh = config.idr.mesh;
  replicas = mesh.enable && cfg.replicas.enable;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  grafana = lib.getExe' cfg.package "grafana";
  home = "${cfg.package}/share/grafana";

  # Where configData puts the service's files.
  base = dirOf config.configData."grafana.ini".path;
  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf base);
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,23}" unit != null
    then "grafana-${unit}"
    else "grafana-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  credentials = "/run/credentials/${unit}.service";

  datasources = import ./datasources.nix {
    inherit top lib pkgs cfg unit mesh;
  };

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  secretsIn = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatMap secretsIn (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap secretsIn value
    else [];
  credentialOf = secret: "grafana-${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  pathOf = secret: "${credentials}/${credentialOf secret}";
  # Grafana reads the file in place of the reference, without surrounding
  # white space.
  fileOf = secret: "$__file{${pathOf secret}}";
  withFiles = top.idr-lib.mapSettingsSecrets fileOf;
  # grafana.ini keys whose value is the path of a file, such as a TLS key or
  # LDAP's configuration.
  namesFile = key: builtins.match ".*_(file|path)|tls_client_(key|cert|ca)|cert_key|client_key" key != null;

  # Grafana reads those of the data sources' file; the provisioner those that
  # it gives Grafana's API.
  datasourceSecrets = lib.unique (secretsIn (removeAttrs cfg.provision.datasources ["datasources"]) ++ secretsIn (map (datasource: removeAttrs datasource ["correlations"]) provisionedDatasources));
  apiSecrets = lib.unique (secretsIn [cfg.provision.alerting cfg.provision.plugins]);
  # Grafana knows which receiver settings it redacts. The build verifies
  # those against the configured Grafana package.
  publicFields = object: protected:
    removeAttrs object [protected]
    // {${protected} = lib.filterAttrs (_: value: !(isSecret value)) (object.${protected} or {});};
  publicProvisioning = [
    (removeAttrs cfg.provision.alerting ["contactPoints"])
    (map (point:
      removeAttrs point ["receivers"]
      // {
        receivers = map (receiver: publicFields receiver "settings") (point.receivers or []);
      }) (cfg.provision.alerting.contactPoints or []))
    (removeAttrs cfg.provision.plugins ["apps"])
    (map (app: publicFields app "secureJsonData") (cfg.provision.plugins.apps or []))
    (map (datasource: datasource.correlations or []) provisionedDatasources)
  ];
  secrets = lib.unique (secretsIn cfg.settings ++ datasourceSecrets);
  # Replicas can name their units and secrets differently. Refer to each
  # secret by its position in the list whose contents the mesh compares. With
  # another secret_key, Grafana cannot read the data sources' secrets that it
  # holds, and takes them again only from a newer declaration.
  provisionSecrets = lib.unique (datasourceSecrets ++ apiSecrets ++ secretsIn (setting "security" "secret_key"));
  provisionCredential = secret: "provision-${toString (lib.lists.findFirstIndex (other: other.path == secret.path) null provisionSecrets)}";

  # grafana.ini. A value is a scalar or a secret, in a section or before the
  # first one, as Grafana's own app_mode.
  atom = types.nullOr (types.oneOf [types.bool types.int types.float types.str types.path top.idr-lib.types.settingsSecret]);
  owned = {
    server = {
      http_port = cfg.port;
      # Grafana listens on every address of its private namespace.
      http_addr = null;
      protocol = null;
    };
    paths = {
      data = state;
      logs = "${state}/log";
      plugins = pluginDirectory;
      provisioning = "${runtime}/provisioning";
    };
    # The provisioner signs in with a token that it signs with a key of
    # each start of Grafana.
    "auth.jwt" =
      {
        enabled = true;
        header_name = provisionerHeader;
        jwk_set_file = "${runtime}/provision/jwks.json";
        username_claim = "sub";
        auto_sign_up = true;
        role_attribute_path = "role";
        role_attribute_strict = true;
        allow_assign_grafana_admin = true;
        expect_claims = builtins.toJSON {iss = "idr-grafana-provision";};
      }
      // lib.optionalAttrs (cfg.provisioning.organizations != []) {
        # Grafana makes the creator the first admin. JWT role sync must not remove the last admin.
        org_attribute_path = "[sub]";
        org_mapping = "idr-provisioner:*:Admin";
      };
  };
  ownedSet = lib.concatLists (lib.mapAttrsToList (section: keys: map (key: "${section}.${key}") (lib.attrNames (lib.filterAttrs (key: _: (cfg.settings.${section}.${key} or null) != null) keys))) owned);
  setting = section: key: cfg.settings.${section}.${key} or null;
  # The INI parser accepts several spellings of each boolean.
  enabled = value: lib.elem value [true 1 "1" "t" "T" "true" "True" "TRUE" "y" "yes" "Yes" "YES" "on" "On" "ON"];
  disabled = value: lib.elem value [false 0 "0" "f" "F" "false" "False" "FALSE" "n" "no" "No" "NO" "off" "Off" "OFF"];
  authProxy = setting "auth.proxy" "enabled";
  proxyWhitelist = setting "auth.proxy" "whitelist";

  databaseUrl = setting "database" "url";
  databaseUrlType = let
    parts =
      if lib.isString databaseUrl
      then builtins.match "([a-z][a-z0-9+.-]*)://.*" (lib.toLower databaseUrl)
      else null;
  in
    if parts == null
    then null
    else lib.head parts;
  databaseType = cfg.settings.database.type or databaseUrlType;

  urlHasPassword = value:
    lib.isString value
    && (builtins.match "[^:/?#]+://[^:/?#@]*:[^/?#@]+@.*" value
      != null
      || builtins.match ".*[?&](ssl)?password=[^&#]+.*" (lib.toLower value) != null);
  connectionString = setting "database" "connection_string";
  connectionHasPassword =
    urlHasPassword connectionString
    || (lib.isString connectionString
      && (builtins.match "(.*[[:space:]])?(ssl)?password[[:space:]]*=[[:space:]]*[^[:space:]].*" (lib.toLower connectionString)
        != null
        || builtins.match "[^:/?#@]+:.+@[^/]*/.*" connectionString != null));

  # A credential can hide the URL scheme, which takes precedence over database.type.
  checkDatabaseUrl = pkgs.writers.writeNu "grafana-database-url" ''
    def main [scheme: string, credential: string] {
      let url = open --raw ($env.CREDENTIALS_DIRECTORY | path join $credential) | str trim
      if not ($url | str lowercase | str starts-with $"($scheme)://") {
        error make --unspanned {msg: $"Grafana's database.url credential must start with ($scheme)://."}
      }
    }
  '';

  meshAddress = "$__env{IDR_GRAFANA_MESH_ADDRESS}";
  gossip = replicas && !disabled (setting "unified_alerting" "enabled") && lib.elem (setting "unified_alerting" "ha_redis_address") [null ""];
  gossipAddress = setting "unified_alerting" "ha_listen_address";
  gossipPort = let
    parts =
      if lib.isString gossipAddress
      then builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" gossipAddress
      else null;
  in
    if parts == null
    then null
    else lib.toIntBase10 (lib.elemAt parts 1);
  validGossipPort = gossipPort != null && gossipPort > 0 && gossipPort <= 65535 && gossipPort != cfg.port;
  gossipPeers = "${meshId}.mesh:${toString gossipPort}";
  needsMeshAddress =
    mesh.enable
    && lib.any (address: lib.isString address && lib.hasInfix meshAddress address)
    ([(setting "rendering" "callback_url")] ++ lib.optionals gossip [gossipAddress (setting "unified_alerting" "ha_advertise_address")]);
  withMeshAddress = pkgs.writers.writeNu "grafana-mesh-address" ''
    def --wrapped main [grafana: path, ...args: string] {
      let addresses = ^${lib.getExe' pkgs.iproute2 "ip"} -json -6 address show dev idr-mesh
      | from json
      | get addr_info
      | flatten
      | where {|address| $address.scope == "global" and $address.prefixlen == 128}
      | get local
      if ($addresses | length) != 1 {
        error make --unspanned {msg: "Grafana requires one IPv6 mesh address on idr-mesh."}
      }
      $env.IDR_GRAFANA_MESH_ADDRESS = ($addresses | first)
      exec $grafana ...$args
    }
  '';

  # Defaults that depend on another key of their section, which a definition
  # of the settings cannot read; the settings replace them.
  defaults =
    lib.optionalAttrs (!replicas && lib.elem (setting "database" "type") [null "sqlite3"]) {
      # One instance, on SQLite.
      database.high_availability = false;
    }
    // lib.optionalAttrs (replicas && databaseUrlType != null) {
      # The resource store also uses database.type to decide whether it is in HA mode.
      database.type = databaseUrlType;
    }
    // lib.optionalAttrs gossip {
      # Memberlist periodically refreshes this name once the mesh starts publishing ready replicas.
      unified_alerting.ha_peers = gossipPeers;
    }
    // lib.optionalAttrs subPathDefault {
      server.serve_from_sub_path = true;
    };
  ini = withFiles (lib.mapAttrs (_: keys:
    if isObject keys
    then
      lib.mapAttrs (key: value:
        if isSecret value && namesFile key
        then pathOf value
        else value)
      keys
    else keys)
  (lib.recursiveUpdate (lib.recursiveUpdate defaults cfg.settings) owned));
  sections = lib.filterAttrs (_: isObject) ini;
  unsectioned = lib.filterAttrs (_: value: !(isObject value)) ini;
  # go-ini, which reads grafana.ini, takes `;` and `#` as the start of a
  # comment, trims white space and the quotes around a value, and continues
  # a line that ends in `\`; it reads nothing between backticks, or between
  # triple quotes up to the last of them.
  plain = text: builtins.match "[^[:space:]\"'`]|[^[:space:]\"'`][^#;]*[^[:space:]\\\\]" text != null && !(lib.hasInfix "#" text) && !(lib.hasInfix ";" text);
  iniValue = value:
    if lib.isBool value
    then lib.boolToString value
    else if lib.isInt value || lib.isFloat value
    then builtins.toJSON value
    else let
      text = "${value}";
    in
      if plain text
      then text
      else if !(lib.hasInfix "`" text)
      then "`${text}`"
      else "\"\"\"${text}\"\"\"";
  unwritable = value: let
    text = "${value}";
  in
    lib.isString value && (lib.hasInfix "\n" text || lib.hasInfix "\r" text || (lib.hasInfix "`" text && lib.hasSuffix "\"" text));
  badValues = lib.concatLists (lib.mapAttrsToList (section: value:
    if isObject value
    then lib.mapAttrsToList (key: _: "${section}.${key}") (lib.filterAttrs (_: unwritable) value)
    else lib.optional (unwritable value) section)
  cfg.settings);
  # Values that hold a secret, by the names Grafana gives them; as text they
  # would be in the store. Grafana's expansions `${VAR}`, `$__env{}` and
  # `$__file{}` read the value on the machine.
  storedSecret = key: value:
    builtins.match ".*([Pp]assword|[Ss]ecret|[Ss]ecret_?[Kk]ey)|renderer_token" key
    != null
    && !(lib.elem value [null ""])
    && !(isSecret value)
    && !(lib.isString value && builtins.match ".*[$](__[A-Za-z0-9_]+)?[{][^}]+}.*" value != null);
  storedSecrets =
    lib.concatLists (lib.mapAttrsToList (section: keys: lib.optionals (isObject keys) (map (key: "settings.${section}.${key}") (lib.attrNames (lib.filterAttrs storedSecret keys)))) cfg.settings)
    ++ lib.concatMap (datasource: lib.optionals (isObject (datasource.secureJsonData or null)) (map (key: "secureJsonData.${key} of data source ${datasource.uid or datasource.name or "without a name"}") (lib.attrNames (lib.filterAttrs storedSecret datasource.secureJsonData)))) provisionedDatasources;
  badNames = lib.filter (name: builtins.match "[A-Za-z0-9_.-]+" name == null) (lib.attrNames cfg.settings ++ lib.concatMap lib.attrNames (lib.attrValues (lib.filterAttrs (_: isObject) cfg.settings)));
  lines = lib.mapAttrsToList (key: value: "${key} = ${iniValue value}");
  iniText =
    lib.concatStringsSep "\n" (lib.optional (unsectioned != {}) (lib.concatLines (lines unsectioned))
      ++ lib.mapAttrsToList (name: keys: lib.concatLines (["[${name}]"] ++ lines keys)) (lib.filterAttrs (_: keys: keys != {}) sections));
  iniFile = pkgs.writeText "grafana-${instance}.ini" iniText;

  # The plugins of the data sources' kinds, after the given ones, which
  # replace those of the same name.
  kindPlugins = {
    loki = pkgs.grafanaPlugins.loki;
    mimir = pkgs.grafanaPlugins.prometheus;
    tempo = pkgs.grafanaPlugins.tempo;
    pyroscope = top.self.packages.${system}.grafana-pyroscope-datasource;
    alertmanager = null;
  };
  plugins =
    cfg.plugins
    ++ lib.filter (plugin: plugin != null) (map (kind: kindPlugins.${kind}) (lib.unique (lib.mapAttrsToList (_: datasource: datasource.kind) cfg.datasources)));
  pluginDirectory = pkgs.linkFarm "grafana-${instance}-plugins" (lib.mapAttrsToList (name: path: {inherit name path;}) (lib.listToAttrs (map (plugin: lib.nameValuePair (plugin.pname or plugin.name) plugin) plugins)));

  # Grafana expands `$` in the values of the data sources' provisioning file
  # that idr writes, where `$$` stands for one.
  literal = value:
    if lib.isString value
    then lib.replaceStrings ["$"] ["$$"] value
    else if isObject value
    then lib.mapAttrs (_: literal) value
    else if lib.isList value
    then map literal value
    else value;
  belowProvision = loc:
    if loc == []
    then []
    else if lib.take 3 loc == ["idr" "grafana" "provision"]
    then lib.drop 3 loc
    else belowProvision (lib.tail loc);
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Grafana provisioning values, merged by uid";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc:
        if belowProvision loc == ["datasources" "datasources"]
        then "uid"
        else null;
    })
    json
    ;
  provisionFile = what: more:
    mkOption {
      type = types.attrsOf json;
      default = {};
      description = ''
        Grafana's provisioning file of ${what}, as Nix attributes;
        `apiVersion` is 1 unless given. ${more}
      '';
    };

  provisionedDatasources = cfg.provision.datasources.datasources or [];
  # The data sources' provisioning file; JSON is YAML. The provisioner gives
  # it the declaration's generation as each data source's version, and the
  # correlations go through Grafana's API.
  datasourceConfig =
    {apiVersion = 1;}
    // cfg.provision.datasources
    // lib.optionalAttrs (cfg.provision.datasources ? datasources) {
      datasources = map (datasource: removeAttrs datasource ["correlations"]) provisionedDatasources;
    };
  datasourcesFile = pkgs.writeText "grafana-${instance}-datasources.yaml" (builtins.toJSON (withFiles datasourceConfig));
  sharedDatasources = top.idr-lib.mapSettingsSecrets (secret: {__idr_secret = provisionCredential secret;}) datasourceConfig;
  versionedDatasources = map (datasource: datasource.uid or datasource.name or "without a name") (lib.filter (datasource: datasource ? version) provisionedDatasources);
  provisionedUids = map (datasource: datasource.uid) (lib.filter (datasource: datasource ? uid) provisionedDatasources);
  # References to data sources among the provisioned ones.
  references = value:
    if isObject value
    then
      lib.concatLists (lib.mapAttrsToList (key: inner:
        if lib.elem key ["datasourceUid" "alertmanagerUid" "targetUID"] && lib.isString inner
        then [inner]
        else references inner)
      value)
    else if lib.isList value
    then lib.concatMap references value
    else [];
  unknownUids = lib.subtractLists provisionedUids (lib.unique (references provisionedDatasources));
  badUids = lib.filter (name: builtins.match "[A-Za-z0-9_-]{1,40}" name == null) (lib.attrNames cfg.datasources);
  displaced = datasources.displaced provisionedDatasources;
  unguarded = lib.attrNames (lib.filterAttrs (_: datasource:
    (cfg.provisioning.organizations != [] || datasource.password != null)
    && (datasource.queryGateway == null || datasource.password == null))
  cfg.datasources);

  resources = import ./resources.nix {
    inherit top lib pkgs cfg unit instance provisionedDatasources;
    credentialOf = provisionCredential;
  };
  provision = lib.getExe resources.provisioner;
  # Where Grafana and its provisioner keep what lasts as long as Grafana
  # runs: the provisioner's key and the provisioning files.
  runtime = "/run/${instance}";
  provisionerHeader = "X-Idr-Provisioner";
  # Verification depends on the local settings and build platform. Only
  # the rendered resources are shared between replicas.
  declarationFile = pkgs.runCommand "grafana-${instance}-declaration" {} ''
    sha256sum < ${resources.bundle} > "$out"
    sha256sum < ${pkgs.writeText "grafana-datasources.json" (builtins.toJSON sharedDatasources)} >> "$out"
  '';
  declaration = mesh.declarations.provisioning;
  loadedDeclaration = "${runtime}/provision/loaded.json";
  # Check the credentials the process has, even as the host rotates them.
  provisionCheck = lib.init declaration.check ++ [loadedDeclaration];

  # The ingress serves Grafana at server.root_url, and passes its path on
  # unchanged.
  ingressIds = map (gateway: gateway.id) (lib.filter (gateway: gateway.ingress != null) (lib.attrValues config.idr.envoy.gateways));
  meshId = mesh.id;
  cluster = "${meshId}-grafana";
  rootUrl = setting "server" "root_url";
  # Scheme, authority, and the path without its final `/`, in segments that
  # Envoy and Grafana match alike.
  rootParts =
    if lib.isString rootUrl
    then builtins.match "([^:/]+)://([^/]*)((/[A-Za-z0-9_~-][A-Za-z0-9._~-]*)*)/?" rootUrl
    else null;
  rootPath =
    if rootParts == null
    then ""
    else lib.elemAt rootParts 2;
  subPathDefault = ingressIds != [] && rootPath != "";
  # A null setting leaves Grafana's default, false.
  servesFromSubPath = enabled (cfg.settings.server.serve_from_sub_path or subPathDefault);
  # Where Grafana answers on its own port.
  servedPath = lib.optionalString servesFromSubPath rootPath;
  public = let
    parsed =
      if rootParts != null && lib.head rootParts == "https"
      then builtins.match "([a-z0-9.-]+)(:([0-9]{1,5}))?" (lib.elemAt rootParts 1)
      else null;
    port = lib.elemAt parsed 2;
  in
    if parsed == null || (port != null && (lib.toIntBase10 port < 1 || lib.toIntBase10 port > 65535))
    then null
    else rec {
      host = lib.head parsed;
      authority = host + lib.optionalString (port != null) ":${port}";
      domains = [authority] ++ lib.optional (port != null && lib.toIntBase10 port == 443) host;
    };
  # Another replica, when one has gone and the ingress does not know it yet.
  retry = lib.optionalAttrs replicas {
    retry_policy = {
      retry_on = "connect-failure";
      num_retries = 2;
    };
  };
  ingressEnvoy = routes: {
    meshClusters.${cluster} = {
      peer = meshId;
      inherit (cfg) port;
    };
    resources.clusters = lib.optional replicas {
      name = cluster;
      health_checks = [
        {
          timeout = "2s";
          interval = "5s";
          no_traffic_interval = "5s";
          unhealthy_threshold = 2;
          healthy_threshold = 1;
          http_health_check =
            {path = "${servedPath}/api/health";}
            // lib.optionalAttrs (public != null) {host = public.authority;};
        }
      ];
    };
    resources.routes = [
      {
        name = routes;
        virtual_hosts = [
          ({
              name =
                if cfg.virtualHost == null
                then cluster
                else cfg.virtualHost;
              # In a shared virtual host, before its own routes.
              routes = lib.mkBefore [
                # Grafana's metrics are for the collector alone.
                {
                  match.path_separated_prefix = "${rootPath}/metrics";
                  direct_response.status = 404;
                }
                # Grafana Live, which streams over WebSocket.
                {
                  match.prefix = "${rootPath}/api/live/";
                  request_headers_to_remove = [provisionerHeader];
                  route =
                    {
                      inherit cluster;
                      timeout = "0s";
                      upgrade_configs = [{upgrade_type = "websocket";}];
                    }
                    // retry;
                }
                # Grafana limits the time of a query by itself.
                {
                  match =
                    if rootPath == ""
                    then {prefix = "/";}
                    else {path_separated_prefix = rootPath;};
                  # Only the provisioner, on the loopback address, signs in so.
                  request_headers_to_remove = [provisionerHeader];
                  route =
                    {
                      inherit cluster;
                      timeout = "0s";
                    }
                    // retry;
                }
              ];
            }
            // lib.optionalAttrs (cfg.virtualHost == null) {
              domains =
                if public == null
                then []
                else public.domains;
            })
        ];
      }
    ];
  };

  # Grafana replaces `$` in the content of a file that provisioning reads,
  # which would change a secret without an error.
  checkProvisionSecrets = pkgs.writers.writeNu "grafana-provisioning-secrets" ''
    def main [...secrets: string] {
      for secret in $secrets {
        let parts = $secret | split row --number 2 ":"
        if (open --raw ($env.CREDENTIALS_DIRECTORY | path join $parts.0) | decode utf-8 | str contains "$") {
          print --stderr $"Grafana cannot provision the secret ($parts.1): it contains `$`, which Grafana replaces in provisioning files."
          exit 1
        }
      }
    }
  '';

  # Grafana has no command that checks its configuration: the build starts
  # it, as the unit does, with stand-ins for the credentials.
  verify = pkgs.writers.writeNu "grafana-verify" (builtins.readFile ./verify.nu);
  verifyEnv = lib.optionalAttrs needsMeshAddress {IDR_GRAFANA_MESH_ADDRESS = "::1";};
  verifyArguments = "${lib.optionalString (lib.elem (setting "remote_cache" "type") ["redis" "memcached"]) "--external-cache "}${grafana} ${home} ${iniFile} ${datasourcesFile} ${credentials} ${provision} ${lib.escapeShellArgs (map credentialOf secrets ++ map provisionCredential apiSecrets)}";
  verified = pkgs.runCommand "grafana-${instance}.ini" verifyEnv ''
    HOME=$PWD ${verify} ${verifyArguments}
    cp ${iniFile} $out
  '';
  # The resources, which Grafana and the provisioner take as the unit would
  # at build time: apart from the settings, so that a changed dashboard
  # leaves Grafana running.
  checkedBundle =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "grafana-${instance}-bundle.json" verifyEnv ''
        HOME=$PWD ${verify} --bundle ${resources.bundle} ${verifyArguments}
        cp ${resources.bundle} $out
      ''
    else resources.bundle;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Grafana on ${unit} needs security.secret_key to read credentials already in its database." [
      (setting "security" "secret_key")
    ])
    top.self.modules.service.preset
    top.self.modules.service.envoy-gateways
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  # Each selected ingress serves Grafana in its own route table.
  options.idr.envoy.gateways = mkOption {
    type = types.attrsOf (types.submodule {
      options.ingress = mkOption {
        type = types.nullOr (types.submodule ({config, ...}: {
          config.envoy = ingressEnvoy config.routes;
        }));
      };
    });
  };

  options.idr.grafana = {
    renderCallback = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      default = "http://[${meshAddress}]:${toString cfg.port}${servedPath}/";
      defaultText = lib.literalMD "The Grafana instance's mesh address, port and serving path";
      description = "Callback URL for an image renderer on the mesh, directed to the replica that signed the render request.";
    };
    package = mkOption {
      type = types.package;
      default = pkgs.grafana;
      defaultText = lib.literalExpression "pkgs.grafana";
      description = "Grafana package to run, by default the one of idr's nixpkgs.";
    };
    port = mkOption {
      type = types.port;
      default = 3000;
      description = "TCP port that Grafana listens on, on every address of its network namespace. Mesh peers reach it at `<mesh id>.mesh` when their entry lists the port in `inbound`.";
    };
    replicas = {
      enable = lib.mkEnableOption "Grafana replicas sharing one SQL database and mesh service ID";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "Mesh PSK shared by every replica for connections between them.";
      };
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf (types.either atom (types.attrsOf atom));};
      default = {};
      example = lib.literalExpression ''
        {
          server.root_url = "https://grafana.example.com/";
          security.secret_key = {sopsFile = ./grafana.enc.json; key = "secret_key"; generate.random.bytes = 32; rotate = null;};
          "auth.generic_oauth".enabled = true;
        }
      '';
      description = ''
        grafana.ini, by section and key, with a section's name as Grafana
        writes it, such as `"auth.generic_oauth"`; values outside a section
        come before the first one. A secret reference can take the place of
        any string: Grafana reads its file when it starts. Under a key that
        names a file, one that ends in `_file` or `_path`, `tls_client_key`,
        `tls_client_cert`, `tls_client_ca`, `cert_key` or `client_key`,
        Grafana gets the path of the secret's file instead, as
        `"auth.ldap".config_file` needs. A null value is left out. idr sets
        `server.http_port` from `port`, and the paths of data, logs, plugins
        and provisioning.
      '';
    };
    plugins = mkOption {
      type = types.listOf types.package;
      default = [];
      example = lib.literalExpression "[pkgs.grafanaPlugins.grafana-lokiexplore-app]";
      description = ''
        Grafana plugins, besides the data source plugins of the kinds in
        `datasources`, which a plugin of the same package name replaces.
        Grafana installs none by itself.
      '';
    };
    virtualHost = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "apps";
      description = ''
        Name of an existing Envoy virtual host in each gateway's
        `ingress.routes` table to which Grafana adds its routes, below the
        path of `server.root_url` and before the host's own routes. The
        host's declaration supplies the domains. By default Grafana declares
        a virtual host of its own for the authority of `server.root_url`.
      '';
    };
    datasources = datasources.option;
    provision = {
      datasources = provisionFile "data sources" ''
        Those of `idr.grafana.datasources` are entries of its
        `datasources`, which merge with an entry of the same `uid`. Grafana
        expands `$` in most values: write `$$` for one. A secret reference
        can take the place of a string outside correlations. Its value must not contain `$`.
        idr sets each data source's `version` from the declaration's
        generation, so that a replica whose declaration is older changes
        none. The `correlations` of an entry go through Grafana's API, as
        the alerting files do.
      '';
      plugins = provisionFile "app plugins' settings" ''
        Their `apps` go through Grafana's API. A plugin that the file no
        longer lists is disabled, unless Grafana always enables it, and its
        secrets are cleared, for one that is not installed once it is
        installed again. Values are literal; a secret reference can take
        the place of a value in `secureJsonData`.
      '';
      alerting = provisionFile "alerting resources" ''
        Their contact points, notification policies, templates, mute
        timings and rule groups go through Grafana's API, and what the
        files no longer declare is removed: `deleteRules` and the other
        entries that remove are not taken. A group names its folder by
        title, a declared folder's or one that idr makes below the root
        folder. Values are literal; a secret reference can take the place
        of a receiver setting that Grafana redacts. Grafana shows these resources as provisioned, read-only.
      '';
    };
    inherit (resources.options) folders dashboards;
    provisioning =
      resources.options.provisioning
      // {
        bundle = mkOption {
          type = types.package;
          readOnly = true;
          default = checkedBundle;
          defaultText = lib.literalMD "built with the machine";
          description = "What the provisioner applies, as JSON: built with the machine, which also has Grafana take it as the unit would.";
        };
      };
  };

  config = {
    assertions =
      resources.assertions
      ++ [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Grafana service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
        }
        {
          assertion = mesh.enable || (!cfg.replicas.enable && cfg.datasources == {} && config.idr.envoy.gateways == {});
          message = "Grafana replicas, mesh data sources and Envoy gateways on ${unit} require the mesh. Outside the mesh use idr.grafana.provision.datasources.";
        }
        {
          assertion = pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform || secretsIn (cfg.provision.alerting.contactPoints or []) == [];
          message = "idr.grafana.provision.alerting of service ${unit}: build on a platform that can run Grafana to verify that it redacts receiver secrets.";
        }
        {
          assertion = secretsIn publicProvisioning == [];
          message = "idr.grafana.provision of service ${unit}: alerting, plugins and correlations accept secret references only in redacted receiver settings and plugin secureJsonData.";
        }
        {
          assertion = isSecret (setting "security" "secret_key");
          message = "idr.grafana.settings.security.secret_key of service ${unit} must be a secret reference: Grafana encrypts the secrets in its database with it.";
        }
        {
          assertion = enabled (setting "security" "disable_initial_admin_creation") || isSecret (setting "security" "admin_password");
          message = "idr.grafana.settings of service ${unit}: set security.disable_initial_admin_creation, or give security.admin_password as a secret reference, so that Grafana creates no admin with the password `admin`.";
        }
        {
          assertion = storedSecrets == [];
          message = "idr.grafana of service ${unit}: give ${lib.concatStringsSep ", " storedSecrets} as secret references: as text they would be in the Nix store.";
        }
        {
          assertion = !(urlHasPassword databaseUrl || connectionHasPassword || urlHasPassword (setting "live" "ha_engine_address"));
          message = "idr.grafana of service ${unit}: give any database URL, database connection string or Grafana Live Redis URL that embeds a password as a secret reference.";
        }
        {
          assertion =
            lib.elem authProxy [null ""]
            || disabled authProxy
            || (lib.isString proxyWhitelist
              && builtins.match "[[:space:]]*[^[:space:]].*" proxyWhitelist != null
              && !(lib.hasInfix "$" proxyWhitelist || lib.hasInfix "%(" proxyWhitelist));
          message = "idr.grafana.settings.\"auth.proxy\" of service ${unit}: set whitelist to a nonempty list of proxy addresses or networks, written literally. Grafana trusts every client when the list is empty.";
        }
        {
          assertion = ownedSet == [];
          message = "idr.grafana.settings of service ${unit} sets ${lib.concatStringsSep ", " ownedSet}: idr sets the port from idr.grafana.port and the paths itself, and Grafana serves plain HTTP on every address.";
        }
        {
          assertion = badNames == [];
          message = "idr.grafana.settings of service ${unit}: the names of sections and keys consist of letters, digits, `_`, `.` and `-`, unlike ${lib.concatStringsSep ", " badNames}.";
        }
        {
          assertion = badValues == [];
          message = "idr.grafana.settings of service ${unit}: grafana.ini cannot hold a line break, or a backtick in a value that ends with `\"`, as in ${lib.concatStringsSep ", " badValues}.";
        }
        {
          assertion = badUids == [];
          message = "idr.grafana.datasources of service ${unit}: a name is the data source's uid, of at most 40 letters, digits, `_` and `-`, unlike ${lib.concatStringsSep ", " badUids}.";
        }
        {
          assertion = unknownUids == [];
          message = "idr.grafana of service ${unit}: provisioned data sources refer to ${lib.concatStringsSep ", " unknownUids}, which are no provisioned data source's uid.";
        }
        {
          assertion = displaced == [];
          message = "idr.grafana of service ${unit}: the passwords of the data sources ${lib.concatStringsSep ", " displaced} are for their query gateways alone. Keep IDR's uid, type, URL, proxy access, organization 1 and basic authentication. Leave the entries read-only in Grafana.";
        }
        {
          assertion = unguarded == [];
          message = "Give the data sources ${lib.concatStringsSep ", " unguarded} of idr.grafana.datasources on ${unit} a queryGateway and a password. A password requires a gateway. With multiple organizations both are required because each organization's admins can add data sources.";
        }
        {
          assertion = lib.all (value: value == null) (lib.attrValues (cfg.settings."auth.jwt" or {}));
          message = "idr.grafana.settings.\"auth.jwt\" of service ${unit}: idr takes Grafana's JWT sign-in for its provisioner.";
        }
        {
          assertion = versionedDatasources == [];
          message = "idr.grafana.provision.datasources of service ${unit}: idr sets the version of every data source from the declaration's generation, which ${lib.concatStringsSep ", " versionedDatasources} set.";
        }
      ]
      ++ lib.optionals replicas [
        {
          assertion =
            lib.elem databaseType ["postgres" "mysql"]
            && (lib.elem databaseUrl [null ""] || isSecret databaseUrl || databaseUrlType == databaseType);
          message = "idr.grafana.replicas of service ${unit} requires a shared PostgreSQL or MySQL database in idr.grafana.settings.database.";
        }
        {
          assertion = !disabled (setting "database" "high_availability");
          message = "idr.grafana.replicas of service ${unit} requires database.high_availability.";
        }
        {
          assertion = !gossip || (validGossipPort && !(lib.elem (cfg.settings.unified_alerting.ha_peers or gossipPeers) [null ""]));
          message = "idr.grafana.replicas of service ${unit} requires unified_alerting.ha_peers and an explicit gossip port in unified_alerting.ha_listen_address, distinct from idr.grafana.port.";
        }
      ]
      ++ lib.optionals (ingressIds != []) [
        {
          assertion = public != null;
          message = "The ingress of service ${unit} serves Grafana at idr.grafana.settings.server.root_url, which must be an HTTPS URL with a DNS host, an optional port, and an optional path whose segments consist of letters, digits, `.`, `_`, `~` and `-` and do not start with `.`.";
        }
        {
          assertion = servedPath == rootPath;
          message = "The ingress of service ${unit} passes the path of idr.grafana.settings.server.root_url on to Grafana, which serves below it only with server.serve_from_sub_path.";
        }
        {
          assertion = cfg.virtualHost == null || rootPath != "";
          message = "idr.grafana.virtualHost of service ${unit} requires a path in idr.grafana.settings.server.root_url: at the root, Grafana would take every request to the host.";
        }
      ];

    idr.grafana.settings = {
      # The journal is collected.
      log.mode = mkDefault "console";
      "log.console".format = mkDefault "json";
      # Nothing reaches out to the internet.
      analytics = {
        reporting_enabled = mkDefault false;
        check_for_updates = mkDefault false;
        check_for_plugin_updates = mkDefault false;
      };
      plugins = {
        preinstall_disabled = mkDefault true;
        public_key_retrieval_disabled = mkDefault true;
        plugin_admin_enabled = mkDefault false;
      };
      news.news_feed_enabled = mkDefault false;
      snapshots.external_enabled = mkDefault false;
      security = {
        disable_gravatar = mkDefault true;
        # Browsers reach Grafana over HTTPS, through an ingress.
        cookie_secure = mkDefault true;
        # Users sign in with OAuth, so there is no admin with a password.
        disable_initial_admin_creation = lib.mkIf (enabled (setting "auth.generic_oauth" "enabled")) (mkDefault true);
      };
      public_dashboards.enabled = mkDefault false;
      auth.disable_login_form = lib.mkIf (enabled (setting "auth.generic_oauth" "enabled")) (mkDefault true);
      "auth.basic".enabled = lib.mkIf (enabled (setting "auth.generic_oauth" "enabled")) (mkDefault false);
      database.high_availability = lib.mkIf replicas (mkDefault true);
      # Memberlist advertises the address it binds to.
      unified_alerting.ha_listen_address = lib.mkIf replicas (mkDefault "[${meshAddress}]:9094");
    };

    idr.grafana.provision = {
      datasources = {
        # The provisioner prunes only while its declaration is current.
        prune = mkDefault true;
        # Correlations go through the API, which takes their values literally.
        datasources = lib.mapAttrsToList (_: datasource: literal (removeAttrs datasource.settings ["correlations"]) // lib.optionalAttrs (datasource.settings ? correlations) {inherit (datasource.settings) correlations;}) cfg.datasources;
      };
    };

    idr.secrets-used = secrets ++ apiSecrets ++ lib.optional replicas cfg.replicas.psk;
    # Grafana and its provisioner read their credentials when they start, so
    # a changed secret restarts them.
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);
    idr.secrets-restarts-units.provision = lib.unique (map (secret: secret.restartTarget) apiSecrets);

    # Built with the machine, so that the build refuses a configuration that
    # Grafana does not start with; the unit runs the same file.
    configData."grafana.ini".source =
      if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
      then verified
      else iniFile;

    process.argv = lib.optional needsMeshAddress withMeshAddress ++ [grafana "server" "--homepath" home "--config" iniFile];

    systemd.service = {
      description = "Grafana ${unit}";
      serviceConfig = {
        # Started once its credentials are in place.
        Type = "exec";
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = state;
        # A failed request to the renderer can include the entire render JWT.
        LogFilterPatterns = lib.mkIf (setting "rendering" "server_url" != null) "~renderKey=";
        LoadCredential = map (secret: "${credentialOf secret}:${toString secret.path}") secrets;
        ExecStartPre =
          ["${provision} start ${runtime}"]
          ++ lib.optional (replicas && isSecret databaseUrl) "${checkDatabaseUrl} ${lib.escapeShellArgs [databaseType (credentialOf databaseUrl)]}"
          ++ lib.optional (datasourceSecrets != []) "${checkProvisionSecrets} ${lib.escapeShellArgs (map (secret: "${credentialOf secret}:${toString secret.path}") datasourceSecrets)}";
        # Started once Grafana answers; failed once it has gone. The wait has
        # no time limit, which would stop a long migration of the database
        # and start it over.
        ExecStartPost = top.idr-lib.waitForHttp pkgs "Grafana" "http://127.0.0.1:${toString cfg.port}${servedPath}/api/health";
        TimeoutStartSec = "infinity";
        Restart = "always";
        RestartSec = "5s";
        TimeoutStopSec = "30s";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"] ++ lib.optional needsMeshAddress "AF_NETLINK";
        # Plugins are programs of their own, which Grafana starts.
        MemoryDenyWriteExecute = false;
        SystemCallFilter = ["@system-service" "~@privileged"];
      };
    };

    # The service's instances apply the declaration that one of them
    # received last, with its secrets: the provisioner of any other applies
    # nothing.
    idr.mesh.declarations.provisioning = lib.mkIf mesh.enable {
      lease = "provisioning";
      file = declarationFile;
      secrets = provisionSecrets;
    };
    idr.mesh.units = lib.optional mesh.enable "provision";
    idr.network.units = lib.optional (!mesh.enable) "provision";
    systemd.services.provision = {
      description = "Provisioner of Grafana ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      # Grafana answers once its unit has started. A restart of Grafana, with
      # a new key, restarts it; a new declaration changes its command.
      after = ["${unit}.service"];
      bindsTo = ["${unit}.service"];
      partOf = ["${unit}.service"];
      serviceConfig = {
        ExecStartPre = lib.mkIf mesh.enable (lib.escapeShellArgs (
          [(lib.head declaration.check) "seal" loadedDeclaration declarationFile]
          ++ map (secret: "%d/${provisionCredential secret}") provisionSecrets
        ));
        # Ready after its first pass, which a deployment waits for.
        Type = "notify";
        ExecStart = lib.escapeShellArgs ([
            provision
            "apply"
            "--bundle"
            checkedBundle
            "--url"
            "http://127.0.0.1:${toString cfg.port}${servedPath}"
            "--key"
            "${runtime}/provision/key"
            "--credentials"
            "%d"
            "--metrics"
            "${runtime}/provision.prom"
            "--datasources"
            datasourcesFile
            "${runtime}/provisioning/datasources/idr.yaml"
            "--interval"
            (toString (top.idr-lib.seconds cfg.provisioning.interval))
          ]
          # Grafana redirects requests for any other host. Its domain is
          # localhost by default.
          ++ lib.optionals (enabled (setting "server" "enforce_domain")) ["--host" (lib.defaultTo "localhost" (setting "server" "domain"))]
          ++ (
            if mesh.enable
            then ["--lease" "/run/idr-mesh/leases/provisioning.json" "--"] ++ provisionCheck
            else ["--generation" "now"]
          ));
        Restart = "on-failure";
        RestartSec = "30s";
        TimeoutStartSec = "15min";
        # Grafana's user, which reads the key in Grafana's runtime directory.
        User = instance;
        ReadWritePaths = [runtime];
        LoadCredential = map (secret: "${provisionCredential secret}:${toString secret.path}") provisionSecrets;
        SystemCallFilter = ["@system-service" "~@privileged"];
        CapabilityBoundingSet = "";
      };
    };

    idr.mesh.peers = lib.mkMerge (
      map (datasource: {${datasources.endpointId datasource}.psk = datasource.psk;}) (lib.attrValues cfg.datasources)
      ++ lib.optional replicas {
        ${meshId} = {
          inherit (cfg.replicas) psk;
          inbound = lib.mkIf (gossip && validGossipPort) (lib.genAttrs ["tcp" "udp"] (proto: {
            inherit proto;
            port = gossipPort;
          }));
        };
      }
      # The ingress reaches Grafana.
      ++ map (id: {
        ${id}.inbound.http = {
          proto = "tcp";
          inherit (cfg) port;
        };
      })
      ingressIds
    );

    idr.network.restartOnAddressChange = mkDefault needsMeshAddress;
    idr.mesh.rolling.enable = lib.mkIf replicas (mkDefault true);
    idr.mesh.healthChecks = lib.mkIf mesh.enable {
      ready.http = {
        inherit (cfg) port;
        path = "${servedPath}/api/health";
      };
    };

    idr.telemetry.metrics.grafana = lib.mkIf (setting "metrics" "enabled" != false && setting "metrics" "enabled" != "false") {
      format = "prometheus";
      tcp = {
        inherit (cfg) port;
        path = "${servedPath}/metrics";
      };
    };
    # The provisioner's passes, written after each one.
    idr.telemetry.metrics.provision = {
      format = "prometheus";
      file = "${runtime}/provision.prom";
    };
    idr.telemetry.alerts.grafana-provision.rules = lib.mapAttrsRecursive (_: mkDefault) {
      GrafanaProvisionFailing = {
        expr = ''idr_grafana_provision_success{source="${unit}"} == 0'';
        for = "30m";
        annotations.summary = "The provisioner of Grafana ${unit} on {{ $labels.machine }} fails to apply the declared resources.";
      };
      GrafanaProvisionBehind = {
        expr = ''idr_grafana_provision_current{source="${unit}"} == 0'';
        for = "1h";
        annotations.summary = "Grafana ${unit} on {{ $labels.machine }} follows the declaration of another replica: a deployment has not reached this machine, or has reached only it.";
      };
    };
  };
}
