top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) mesh network;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  cfg = config.idr.forgejo-runner-cache;
  inherit (cfg) port secret;
  state = "forgejo-cache-${top.idr-lib.shortHash 16 unit}";
  clients = lib.attrValues cfg.clients;
  remote = lib.filter (client: client.meshId != null && client.psk != null) clients;
  clientOptions = lib.modules.importApply ./client-options.nix top;
  grant = name: client: {config, ...}: let
    local = client.meshId == null;
    host =
      if local
      then "127.0.0.1"
      else "${mesh.id}.mesh";
  in {
    _class = "service";
    key = "${toString ./service-module.nix}#${host}#${unit}#${name}";
    imports =
      [clientOptions]
      ++ lib.optionals (!local) [(lib.modules.importApply ../mesh/service-module.nix top) mesh.peers.${client.meshId}.module];
    assertions = [
      {
        assertion =
          if local
          then config.idr.network.namespace == network.namespace
          else config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
        message = "Use the namespace or mesh identity declared for Forgejo Runner cache ${unit} client ${name}.";
      }
    ];
    idr.forgejo-runner-cache-client.${name} = {
      url = "http://${host}:${toString port}/";
      secret =
        if local
        then secret
        else top.idr-lib.secretSourceOf secret;
    };
    idr.secrets-used = [config.idr.forgejo-runner-cache-client.${name}.secret];
  };
  settings = pkgs.writers.writeJSON "forgejo-cache.json" {
    log.level = cfg.logLevel;
    cache = {
      inherit port;
      dir = "/var/lib/${state}";
      # Upstream listens on all interfaces. An explicit host avoids outbound
      # address discovery when the namespace has no default route.
      host = "127.0.0.1";
      secret_url = "file:$CREDENTIALS_DIRECTORY/cache-secret";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    clientOptions
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${state}";};})
    (top.idr-lib.blockSecretRotation "Forgejo Runner cache ${unit} accepts one shared secret. Switch pools to a second cache before retiring the old credential." [secret])
  ];
  options.idr.forgejo-runner-cache = {
    package = lib.mkPackageOption pkgs "forgejo-runner" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8088;
      description = "HTTP port of the standalone cache server in its private namespace.";
    };
    secret = mkOption {
      type = top.idr-lib.types.secret;
      description = "Shared credential for the server and the proxies of all its runners.";
    };
    logLevel = mkOption {
      type = types.enum ["trace" "debug" "info" "warn" "warning" "error" "fatal" "panic"];
      default = "info";
      description = "Log level of Forgejo Runner's cache server.";
    };
    clients = mkOption {
      default = {};
      description = "Clients sharing this cache and credential. A local client joins the cache's private namespace.";
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Mesh ID of the worker pool. Omit for workers in the server's namespace.";
          };
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "WireGuard preshared key for a mesh client.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import on the worker pool for idr.forgejo-runner-cache-client.<name> and the mesh grant, if any.";
          };
        };
        config.module = grant name config;
      }));
    };
  };
  config = {
    assertions = [
      {
        assertion =
          !lib.elem network.namespace ["root" "physical"]
          && !lib.any (top.idr-lib.portsOverlap {
            proto = "tcp";
            inherit port;
          })
          network.published;
        message = "Place Forgejo Runner cache ${unit} in a private namespace and keep its HTTP port off the physical network.";
      }
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) clients;
        message = "Give each client of Forgejo Runner cache ${unit} both meshId and psk or neither.";
      }
      {
        assertion = remote == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) remote && secret ? source);
        message = "For remote clients of Forgejo Runner cache ${unit}, use distinct server and worker mesh IDs and a secret carrying its source.";
      }
    ];
    idr.secrets-used = [secret] ++ map (c: c.psk) remote;
    idr.secrets-restarts = [secret.restartTarget];
    idr.mesh = mkIf mesh.enable {
      healthChecks.cache.tcp = {inherit port;};
      peers = lib.mkMerge (map (c: {
          ${c.meshId} = {
            inherit (c) psk;
            inbound.cache = {
              proto = "tcp";
              inherit port;
            };
          };
        })
        remote);
    };
    process.argv = [(lib.getExe cfg.package) "cache-server" "--config" settings];
    systemd.service = {
      description = "Forgejo Actions cache for ${unit}";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        StateDirectory = state;
        StateDirectoryMode = "0700";
        WorkingDirectory = "/var/lib/${state}";
        UMask = "0077";
        AmbientCapabilities = lib.optional (port < 1024) "CAP_NET_BIND_SERVICE";
        LoadCredential = ["cache-secret:${secret.path}"];
        # Upstream exits successfully without a listener for a blank secret.
        ExecStartPre = ["${pkgs.gnugrep}/bin/grep -q '[^[:space:]]' %d/cache-secret"];
      };
    };
    idr.telemetry.alerts.idr-forgejo-runner-cache = mkIf config.idr.telemetry.collecting {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrForgejoRunnerCacheErrors = {
          expr = ''sum by (machine, source) (count_over_time({source=${builtins.toJSON unit},job="journal"} |~ "level=(error|fatal|panic) " [5m])) >= 3'';
          annotations.summary = "Forgejo Runner cache {{ $labels.source }} on {{ $labels.machine }} repeatedly failed requests or storage operations.";
        };
      };
    };
  };
}
