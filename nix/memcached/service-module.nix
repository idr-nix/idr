top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  inherit (config.idr) mesh telemetry;
  unit = config.systemd.unitName;
  cfg = config.idr.memcached;
  inherit (cfg) port metrics;
  clients = lib.attrValues cfg.clients;
  tcpPort = types.ints.between 1 65535;
  files = lib.filter top.idr-lib.isSecret cfg.extraArgs;
  credential = file: "file-${top.idr-lib.shortHash 16 (toString file.path)}";
  argument = arg:
    if top.idr-lib.isSecret arg
    then "/run/credentials/${unit}.service/${credential arg}"
    else arg;
  reserved = arg: lib.isString arg && builtins.match "(-[pUsldum].*|--(port|udp-port|unix-socket|listen|daemon|user|memory-limit)(=.*)?)" arg != null;
  # The exporter uses the unauthenticated text protocol for stats.
  flags = map (arg:
    if lib.isString arg
    then arg
    else "")
  cfg.extraArgs;
  noStats =
    lib.any (flag: builtins.match "(-Y.*|--auth-file(=.*)?|-Bbinary|--protocol=binary)" flag != null) flags
    || lib.any (pair: lib.elem pair [["-B" "binary"] ["--protocol" "binary"]]) (lib.zipListsWith (a: b: [a b]) flags (lib.drop 1 flags));
  own = ''source=${builtins.toJSON unit},endpoint="memcached"'';
  server = "Memcached {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
  ];

  options.idr.memcached = {
    package = mkOption {
      type = types.package;
      default = pkgs.memcached;
      defaultText = lib.literalExpression "pkgs.memcached";
      description = "Memcached server package.";
    };
    port = mkOption {
      type = tcpPort;
      default = 11211;
      description = "Memcached TCP port inside the private namespace.";
    };
    memoryMiB = mkOption {
      type = types.ints.positive;
      default = 64;
      description = "Memory in MiB for cached items. Connections and other server overhead use additional memory.";
    };
    extraArgs = mkOption {
      type = types.listOf (types.either types.str top.idr-lib.types.secret);
      default = [];
      description = "Additional Memcached arguments, one word per element. Give a secret file as a runtime secret. IDR manages the TCP listener, item memory, user and foreground operation.";
      example = ["-I" "2m" "-c" "2048"];
    };
    metrics = {
      enable = mkOption {
        type = types.bool;
        default = telemetry.collecting;
        defaultText = lib.literalExpression "config.idr.telemetry.collecting";
        description = "Run the Prometheus Memcached exporter on loopback in the cache namespace.";
      };
      port = mkOption {
        type = tcpPort;
        default = 9150;
        description = "Loopback HTTP port of the Memcached exporter.";
      };
    };
    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh identity allowed to use this cache.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key shared with the application.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Application module granting mesh access and supplying idr.memcached-client.<name>.";
          };
        };
        config.module = {config, ...}:
          assert lib.assertMsg mesh.enable "Enable the mesh on Memcached ${unit} to import client ${name}."; {
            _class = "service";
            key = "${toString ./service-module.nix}#${mesh.id}#${name}";
            imports = [(lib.modules.importApply ../mesh/service-module.nix top) mesh.peers.${client.meshId}.module];
            options.idr.memcached-client.${name} = {
              host = mkOption {
                type = types.str;
                readOnly = true;
                description = "Mesh DNS name of the ready cache instances.";
              };
              port = mkOption {
                type = tcpPort;
                readOnly = true;
                description = "Memcached TCP port.";
              };
              address = mkOption {
                type = types.str;
                readOnly = true;
                description = "Memcached host and port for this client.";
              };
            };
            config = {
              assertions = [
                {
                  assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
                  message = "Use the mesh identity and cluster declared for Memcached client ${name}.";
                }
              ];
              idr.memcached-client.${name} = {
                host = "${mesh.id}.mesh";
                inherit port;
                address = "${mesh.id}.mesh:${toString port}";
              };
            };
          };
      }));
      default = {};
      description = "Mesh applications granted access to all items in this cache.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Memcached ${unit} a mesh ID or join a private network namespace.";
      }
      {
        assertion = clients == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) clients);
        message = "Memcached ${unit} needs a mesh ID distinct from each declared client's.";
      }
      {
        assertion = !metrics.enable || port != metrics.port;
        message = "Give Memcached ${unit} and its exporter distinct ports.";
      }
      {
        assertion = !metrics.enable || !noStats;
        message = "The exporter for Memcached ${unit} needs the text protocol without authentication. Disable metrics.enable for an auth file or a binary-only server.";
      }
      {
        assertion = !lib.any reserved cfg.extraArgs;
        message = "Memcached ${unit} runs in the foreground as its own user. Use port and memoryMiB, and leave listener flags out of extraArgs.";
      }
    ];
    idr.secrets-used = files ++ map (client: client.psk) clients;
    idr.secrets-restarts = map (file: file.restartTarget) files;
    idr.mesh = mkIf mesh.enable {
      healthChecks.memcached.tcp = {inherit port;};
      peers = lib.mkMerge (map (c: {
          ${c.meshId} = {
            inherit (c) psk;
            inbound.memcached = {
              proto = "tcp";
              inherit port;
            };
          };
        })
        clients);
      units = lib.optional metrics.enable "exporter";
    };
    idr.network.units = lib.optional (metrics.enable && !mesh.enable) "exporter";
    process.argv =
      [
        (lib.getExe cfg.package)
        "-p"
        (toString port)
        "-U"
        "0"
        "-m"
        (toString cfg.memoryMiB)
      ]
      ++ map argument cfg.extraArgs;
    systemd.service = {
      description = "Memcached ${unit}";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        AmbientCapabilities = lib.optional (port < 1024) "CAP_NET_BIND_SERVICE";
        LoadCredential = lib.unique (map (file: "${credential file}:${file.path}") files);
      };
    };
    systemd.services = mkIf metrics.enable {
      exporter = {
        description = "Export Memcached metrics for ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        after = ["${unit}.service"];
        partOf = ["${unit}.service"];
        serviceConfig = {
          Type = "exec";
          AmbientCapabilities = lib.optional (metrics.port < 1024) "CAP_NET_BIND_SERVICE";
          ExecStart = config.systemd.lib.escapeSystemdExecArgs [
            (lib.getExe pkgs.memcached-exporter)
            "--memcached.address=127.0.0.1:${toString port}"
            "--web.listen-address=127.0.0.1:${toString metrics.port}"
            "--no-collector.slab"
          ];
          Restart = "on-failure";
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
        };
      };
    };
    idr.telemetry = mkIf metrics.enable {
      metrics.memcached = {
        format = "prometheus";
        tcp = {
          address = "127.0.0.1";
          port = metrics.port;
        };
      };
      alerts.idr-memcached.rules = mkIf telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrMemcachedUnavailable = {
          expr = ''up{${own}} == 1 unless on(machine, source) (memcached_up{${own}} == 1)'';
          for = "2m";
          annotations.summary = "${server} cannot be scraped.";
        };
        IdrMemcachedConnections = {
          expr = "increase(memcached_connections_rejected_total{${own}}[5m]) > 0 or memcached_current_connections{${own}} > 0.9 * memcached_max_connections{${own}}";
          for = "2m";
          annotations.summary = "${server} is running out of connections.";
        };
      });
    };
  };
}
