top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (config.idr) mesh;
  cfg = config.idr.temporal;
  inherit (cfg) replicas settings;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  server = lib.getExe' cfg.package "temporal-server";
  unit = config.systemd.unitName;
  runtime = "temporal-${unit}";
  file = "/run/${runtime}/server.yaml";
  dynamic = "/run/${runtime}/dynamic.yaml";
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    jsonList
    ;

  defaults = {
    frontend = {
      grpcPort = cfg.port;
      membershipPort = 6933;
    };
    internal-frontend = {
      grpcPort = 7236;
      membershipPort = 6936;
    };
    history = {
      grpcPort = 7234;
      membershipPort = 6934;
    };
    matching = {
      grpcPort = 7235;
      membershipPort = 6935;
    };
    worker = {
      grpcPort = 7239;
      membershipPort = 6939;
    };
  };
  rpc = name: settings.services.${name}.rpc;
  tcp = port: {
    inherit port;
    proto = "tcp";
  };
  internal = lib.concatMapAttrs (name: _: {
    "member-${name}" = tcp (rpc name).membershipPort;
    "rpc-${name}" = tcp (rpc name).grpcPort;
  }) (lib.genAttrs cfg.services (_: {}));
  ports =
    map (entry: entry.port) (lib.attrValues internal)
    ++ lib.filter (p: p != null && p != 0) [
      (settings.services.frontend.rpc.httpPort or null)
      (settings.services.internal-frontend.rpc.httpPort or null)
      (settings.global.pprof.port or null)
      (config.idr.telemetry.metrics.temporal.tcp.port or null)
    ];
  first = lib.findFirst (s: lib.elem s cfg.services) "worker" ["frontend" "internal-frontend" "history" "matching"];
  endpoint = rpc first;
  tls = settings.global.tls or {};
  group =
    if first == "frontend"
    then "frontend"
    else "internode";
  serverTLS = tls.${group}.server or {};
  healthName =
    {
      frontend = "WorkflowService";
      internal-frontend = "WorkflowService";
      history = "HistoryService";
      matching = "MatchingService";
      worker = "WorkerService";
    }.${
      first
    };
  address = endpoint.bindOnIP or "";
  check = {
    port = endpoint.grpcPort;
    host =
      if lib.elem address ["::" ""]
      then "::1"
      else if address == "0.0.0.0"
      then "127.0.0.1"
      else address;
  };
  health =
    if (serverTLS.keyFile or "") != "" || (serverTLS.keyData or "") != ""
    then {tcp = check;}
    else {
      grpc = check // {service = "temporal.api.workflowservice.v1.${healthName}";};
    };

  # The global TLS provider can refresh certificates per connection, but
  # newClientTLSConfig caches the pool from rootCaFiles. Persistence clients
  # and inline settings also need a restart.
  walk = path: value: let
    key = lib.last path;
    fileField = lib.elem key ["certFile" "keyFile" "caFile" "clientCaFiles" "rootCaFiles" "credentialsPath"];
    live = lib.take 2 path == ["global" "tls"] && key != "rootCaFiles" && builtins.match ".*[1-9].*" (toString (tls.refreshInterval or "")) != null;
    collect = values: {
      files = lib.concatMap (x: x.files) values;
      restarts = lib.concatMap (x: x.restarts) values;
    };
  in
    if top.idr-lib.isSecret value && fileField
    then {
      setting = value.path;
      files = [value];
      restarts = lib.optional (!live) value.restartTarget;
    }
    else if lib.isAttrs value && !(value ? outPath) && !(top.idr-lib.isSecret value)
    then let
      entries = lib.mapAttrs (k: walk (path ++ [k])) value;
    in
      collect (lib.attrValues entries) // {setting = lib.mapAttrs (_: entry: entry.setting) entries;}
    else if lib.isList value
    then let
      entries = map (walk path) value;
    in
      collect entries // {setting = map (entry: entry.setting) entries;}
    else if lib.elem key ["password" "keyData" "secretAccessKey" "token"] && value != null && value != "" && !(top.idr-lib.isSecret value)
    then throw "Use a secret for idr.temporal.settings.${lib.concatStringsSep "." path} on ${unit}."
    else {
      setting = value;
      files = [];
      restarts = [];
    };
  static = walk [] settings;
  liveFiles =
    lib.unique (map (s: s.reloadTarget)
      (lib.filter (s: !lib.elem s.restartTarget static.restarts) static.files));
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = runtime;
    settings = static.setting;
  };
  canRun = pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform;
  verified = pkgs.runCommand "temporal-static-checked" {} ''
    ln -s ${rendered.placeholders} production.yaml
    ${server} --config . --env production render-config > "$out"
  '';
  # The dynamic file reader compares mtimes and ignores older or equal
  # timestamps. Copy out of the store on each switch, including rollbacks.
  dynamicConfig = top.idr-lib.mapSettingsSecrets (_: throw "Temporal logs dynamic setting values. Do not put secrets in idr.temporal.dynamicConfig.") cfg.dynamicConfig;
  raw = pkgs.writeText "temporal-dynamic.yaml" (builtins.toJSON dynamicConfig);
  verifiedDynamic =
    if canRun
    then
      pkgs.runCommand "temporal-dynamic.yaml" {} ''
        ${server} validate-dynamic-config ${raw} > validation
        cat validation
        if grep -E '^  (error:|warning: validation failed:)' validation; then exit 1; fi
        cp ${raw} "$out"
      ''
    else raw;
  installDynamic = [
    "${pkgs.coreutils}/bin/cp ${config.configData."dynamic.yaml".path} ${dynamic}.new"
    "${pkgs.coreutils}/bin/mv ${dynamic}.new ${dynamic}"
  ];
  broadcast = pkgs.writers.writeNu "temporal-address" (builtins.readFile ../mesh/own-address.nu
    + ''
      def main [ip: path, file: path] {
        let address = own-address $ip
        let settings = open --raw $file | from json
        $settings | upsert global.membership.broadcastAddress $address | to json --raw | save --force $file
      }
    '');
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./persistence.nix {inherit top file;})
    (lib.modules.importApply ./provision.nix top)
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.temporal = {
    package = mkOption {
      type = types.package;
      default = pkgs.temporal;
      defaultText = lib.literalExpression "pkgs.temporal";
      description = "Temporal server and schema tools.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 7233;
      description = "gRPC port of the application frontend.";
    };
    services = mkOption {
      type = types.nonEmptyListOf (types.enum (lib.attrNames defaults));
      default = lib.attrNames defaults;
      description = "Services to start together. Each starts its own membership listener. Run all five by default.";
    };
    replicas = {
      enable = lib.mkEnableOption "Temporal replicas sharing a database and discovering one another on the mesh";
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key shared by replicas.";
      };
    };
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      apply = import ./auth.nix lib;
      description = ''
        Native Temporal static settings. File settings accept secret references
        as paths, other settings receive secret values at startup. Configure
        `global.authorization.jwtKeyProvider.keySourceURIs` and
        `global.authorization.audience` for the default JWT claim mapper and
        authorizer with a one-minute key refresh. Set `persistence.numHistoryShards`
        before the first start. Temporal retains that count in the database.
      '';
    };
    dynamicConfig = mkOption {
      type = types.attrsOf jsonList;
      default = {};
      description = ''
        Temporal dynamic configuration, keyed by setting name with lists of
        constrained values. Temporal reads changes without restarting and
        logs the values. Use static settings for secrets.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Temporal ${unit} a private namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = !replicas.enable || (mesh.enable && !mesh.singleton.enable && replicas.psk != null);
        message = "Enable the mesh with a shared replica PSK and no singleton for Temporal replicas on ${unit}.";
      }
      {
        assertion = !replicas.enable || !(settings.global.membership ? broadcastAddress);
        message = "Temporal ${unit} replicas advertise their mesh address. Leave global.membership.broadcastAddress unset.";
      }
      {
        assertion = lib.allUnique cfg.services && lib.allUnique ports && lib.all (types.ints.between 1 65535).check ports;
        message = "Use distinct Temporal services and separate valid RPC, membership, HTTP, profiling and metrics ports for ${unit}.";
      }
      {
        assertion = (rpc "frontend").grpcPort == cfg.port;
        message = "Set the Temporal frontend gRPC port using idr.temporal.port for ${unit}.";
      }
      {
        assertion = lib.all (store: store != null && settings.persistence.datastores ? ${store}) [
          (settings.persistence.defaultStore or null)
          (settings.persistence.visibilityStore or null)
        ];
        message = "Set idr.temporal.postgresql or configure both persistence datastores in idr.temporal.settings for ${unit}.";
      }
      {
        assertion = settings.clusterMetadata.clusterInformation ? ${settings.clusterMetadata.currentClusterName or ""};
        message = "Configure Temporal clusterMetadata.clusterInformation for the current cluster on ${unit}.";
      }
    ];
    idr.temporal.settings = {
      log.stdout = mkDefault true;
      log.level = mkDefault "info";
      persistence.numHistoryShards = mkDefault 512;
      services =
        lib.mapAttrs (name: ports: {
          rpc =
            lib.mapAttrs (_: mkDefault) ports
            // {
              bindOnIP = mkDefault (
                if replicas.enable || (name == "frontend" && mesh.enable)
                then "::"
                else "::1"
              );
            };
        })
        # An internal-frontend stanza directs the server's own calls to that
        # service even if the process did not start it.
        (removeAttrs defaults (lib.optional (!lib.elem "internal-frontend" cfg.services) "internal-frontend"));
      global.membership = {
        maxJoinDuration = mkDefault "30s";
        broadcastAddress = mkIf (!replicas.enable) (mkDefault "::1");
      };
      clusterMetadata = mkDefault {
        enableGlobalNamespace = false;
        failoverVersionIncrement = 10;
        masterClusterName = "active";
        currentClusterName = "active";
        clusterInformation.active = {
          enabled = true;
          initialFailoverVersion = 1;
          rpcAddress = "[::1]:${toString cfg.port}";
        };
      };
      dcRedirectionPolicy.policy = mkDefault "noop";
      dynamicConfigClient = {
        filepath = dynamic;
        pollInterval = mkDefault "10s";
      };
    };

    idr.secrets-used = rendered.secrets ++ static.files ++ lib.optional (replicas.enable && replicas.psk != null) replicas.psk;
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ static.restarts);
    idr.mesh = mkIf mesh.enable {
      healthChecks.ready = health;
      rolling.enable = mkDefault replicas.enable;
      peers = mkIf replicas.enable {
        ${mesh.id} = {
          psk = mkIf (replicas.psk != null) replicas.psk;
          inbound = internal;
        };
      };
    };
    idr.network.restartOnAddressChange = mkIf replicas.enable (mkDefault true);

    configData."dynamic.yaml".source = verifiedDynamic;
    process.argv =
      [server "--config-file" file]
      ++ lib.optional ((settings.global.authorization.authorizer or "") == "") "--allow-no-auth"
      ++ ["start"]
      ++ lib.concatMap (name: ["--service" name]) cfg.services;
    systemd.service = {
      description = "Temporal ${unit}";
      environment = {
        # The pure-Go user lookup used for telemetry needs HOME, which
        # systemd leaves unset for a dynamic user without a home directory.
        HOME = mkDefault "/run/${runtime}";
        TEMPORAL_VERSION_CHECK_DISABLED = mkDefault "true";
      };
      wants = liveFiles;
      after = liveFiles;
      restartTriggers = lib.optional canRun verified;
      reloadTriggers = [verifiedDynamic];
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        LoadCredential = rendered.credentials;
        SupplementaryGroups = lib.unique (map (secret: secret.group) static.files);
        ExecStartPre = lib.mkBefore (
          [(rendered.render file)]
          ++ lib.optional replicas.enable "${broadcast} ${lib.getExe' pkgs.iproute2 "ip"} ${file}"
          ++ installDynamic
        );
        ExecReload = installDynamic;
        UMask = "0077";
        RestartSec = 5;
        TimeoutStartSec = mkDefault "10min";
        TimeoutStopSec = mkDefault "5min";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"] ++ lib.optional replicas.enable "AF_NETLINK";
        AmbientCapabilities = lib.optional (lib.any (p: p < 1024) ports) "CAP_NET_BIND_SERVICE";
      };
    };
  };
}
