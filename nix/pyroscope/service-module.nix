top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  cfg = config.idr.pyroscope;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  pyroscope = lib.getExe cfg.package;

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."pyroscope.json".path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance = top.idr-lib.boundedName {
    prefix = "pyroscope-";
    name = unit;
  };
  # Pyroscope keeps its state below its working directory, where its default
  # paths lead. Setting some of them moves only part of it: Raft's snapshots
  # stay.
  state = "/var/lib/${instance}";
  # The same directory on the host, also before the dynamic user's first start
  # since a boot.
  hostState = "/var/lib/private/${instance}";
  configFile = "/run/${instance}/config.json";

  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Pyroscope configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;

  isObject = value: lib.isAttrs value && !(top.idr-lib.isSecret value);
  at = path: value:
    if path == []
    then value
    else if isObject value && value ? ${lib.head path}
    then at (lib.tail path) value.${lib.head path}
    else null;
  setting = path: at path cfg.settings;
  ownedSettings = lib.filter (path: setting path != null) [["server" "http_listen_port"] ["server" "http_listen_address"]];

  # Where Pyroscope answers /ready and serves its own metrics and profiles:
  # its admin server when the settings start one, the port of its API
  # otherwise.
  adminModes = ["disabled" "additional" "exclusive"];
  # Pyroscope reads an omitted mode as `disabled`.
  adminMode = let
    mode = setting ["admin_server" "mode"];
  in
    if mode == null
    then "disabled"
    else mode;
  adminServed = lib.elem adminMode ["additional" "exclusive"];
  # The address at which a listener answers inside its own namespace. Go
  # listens on both families on all addresses.
  local = address:
    if lib.elem address ["" "::" "0.0.0.0"]
    then "127.0.0.1"
    else address;
  adminAddress = let
    address = setting ["admin_server" "http_listen_address"];
  in
    if lib.isString address
    then local address
    else null;
  adminPort = setting ["admin_server" "http_listen_port"];
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
  adminReachable =
    adminAddress
    != null
    && (top.idr-lib.isIPv6 adminAddress || builtins.match "${octet}\\.${octet}\\.${octet}\\.${octet}" adminAddress != null)
    && lib.isInt adminPort
    && adminPort >= 1
    && adminPort <= 65535;
  operational =
    if adminServed && adminReachable
    then {
      address = adminAddress;
      port = adminPort;
    }
    else {
      address = "127.0.0.1";
      inherit (cfg) port;
    };
  authority =
    if top.idr-lib.isIPv6 operational.address
    then "[${operational.address}]:${toString operational.port}"
    else "${operational.address}:${toString operational.port}";

  mesh = config.idr.mesh;
  replicas = mesh.enable && cfg.replicas.enable;
  gossipPort = setting ["memberlist" "bind_port"];
  grpcPort = setting ["server" "grpc_listen_port"];
  raftBind = setting ["metastore" "raft" "bind_address"];
  raftAuthority =
    if lib.isString raftBind
    then builtins.match "([[][0-9a-fA-F:.]+[]]|[^:]*):([1-9][0-9]{0,4})" raftBind
    else null;
  raftPort =
    if raftAuthority == null
    then null
    else lib.toInt (lib.elemAt raftAuthority 1);
  isPort = port: lib.isInt port && port >= 1 && port <= 65535;
  internalPorts = [gossipPort grpcPort raftPort];
  count = setting ["metastore" "raft" "bootstrap_expect_peers"];
  bootstrapPeers = setting ["metastore" "raft" "bootstrap_peers"];
  discoversMetastore = bootstrapPeers == null || setting ["metastore" "address"] == null;
  customRaftIdentity = lib.any (key: setting ["metastore" "raft" key] != null) ["advertise_address" "server_id"];
  backend = setting ["storage" "backend"];
  loopback = address:
    lib.isString address
    && (lib.elem address ["localhost" "::1"] || lib.any (prefix: lib.hasPrefix prefix address) ["127." "localhost:" "[::1]"]);
  localSettings = lib.filter (path: loopback (setting path)) [
    ["server" "grpc_listen_address"]
    ["memberlist" "advertise_addr"]
    ["distributor" "ring" "instance_addr"]
    ["overrides_exporter" "ring" "instance_addr"]
    ["segment_writer" "lifecycler" "address"]
    ["metastore" "address"]
    ["metastore" "raft" "bind_address"]
    ["metastore" "raft" "advertise_address"]
  ];
  gossipAddresses = setting ["memberlist" "bind_addr"];
  ringStores = map setting [
    ["distributor" "ring" "kvstore" "store"]
    ["overrides_exporter" "ring" "kvstore" "store"]
    ["segment_writer" "lifecycler" "ring" "kvstore" "store"]
  ];
  voters = "pyroscope-voters";
  proposesVoters = replicas && discoversMetastore;
  raftDir = let
    dir = setting ["metastore" "raft" "dir"];
  in
    if dir == null
    then "data/v2/metastore/raft"
    else dir;
  launcher = lib.getExe (pkgs.writers.writeNuBin "idr-pyroscope-replica" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.curl pkgs.getent systemdPackage])];
  } (builtins.readFile ../mesh/own-address.nu + builtins.readFile ../mesh/await-peer.nu + builtins.readFile ./replica.nu));

  wrongCollectors = lib.attrNames (lib.filterAttrs (_: collector: lib.any (port: port != cfg.port) collector.ports) cfg.collectors);

  replicaDefaults = lib.optionalAttrs replicas {
    memberlist = lib.optionalAttrs (isPort gossipPort) {
      advertise_port = gossipPort;
      join_members = ["dns+${mesh.id}.mesh:${toString gossipPort}"];
    };
    query_backend = lib.optionalAttrs (isPort grpcPort) {
      address = "localhost:${toString grpcPort}";
    };
  };
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = lib.recursiveUpdate (lib.recursiveUpdate replicaDefaults cfg.settings) {server.http_listen_port = cfg.port;};
  };
  # Pyroscope parses and validates the settings, with the text `secret` in
  # place of each secret, without touching disk or network.
  checked =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${instance}.json" {} ''
        ${pyroscope} -config.file=${rendered.placeholders} -modules > /dev/null
        cp ${rendered.placeholders} "$out"
      ''
    else rendered.placeholders;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./alerts.nix {
      inherit unit;
      # Explicit Raft peers can be outside the mesh service, and lead there.
      cluster =
        if replicas && bootstrapPeers == null
        then mesh.id
        else null;
    })
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = hostState;};})
  ];

  options.idr.pyroscope = {
    package = mkOption {
      type = types.package;
      default =
        if cfg.replicas.enable
        then top.self.packages.${system}.pyroscope-mesh
        else pkgs.pyroscope;
      defaultText = lib.literalExpression "if config.idr.pyroscope.replicas.enable then inputs.idr.packages.\${system}.pyroscope-mesh else pkgs.pyroscope";
      description = "Pyroscope package to run.";
    };
    port = mkOption {
      type = types.port;
      default = 4040;
      description = "TCP port of Pyroscope's HTTP API, which takes profiles and answers queries on every address of its network namespace.";
    };
    gateway.id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      example = "10c100000011";
      description = ''
        Mesh ID of the gateway that takes the collectors' pushes in place of
        Pyroscope; null for none, when the collectors reach Pyroscope's API directly.
        The gateway is the sub-service `gateway`, an Envoy service, linked to
        Pyroscope's instance on its machine, and comes with the `module` of the
        sinks that name it. It takes only their pushes, each on the sink's
        port, to the sink's tenant, and Pyroscope takes no collectors other than
        through it. Envoy's settings are those of `services.gateway`.
      '';
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      description = ''
        Pyroscope's configuration, in its own format. A secret, as a secret
        reference or a SOPS source, can take the place of any value, such as
        `storage.s3.secret_access_key`: Pyroscope reads it on the machine, and
        a change restarts Pyroscope. Pyroscope checks the settings when the
        machine is built, with the text `secret` in place of each secret.
        Lists concatenate. A null setting is omitted.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "Pyroscope v2 replicas sharing a fixed metastore quorum on the mesh";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "WireGuard preshared key that all replicas of this Pyroscope service share.";
      };
    };
    collectors = mkOption {
      type = types.attrsOf (types.submodule {
        options.ports = mkOption {
          type = types.listOf types.port;
          default = [];
          apply = lib.unique;
          internal = true;
          description = "The ports that the collector sends profiles to directly, which must be `idr.pyroscope.port`.";
        };
      });
      default = {};
      internal = true;
      description = "Collectors that send profiles to this Pyroscope, by their mesh ID, as the sink modules of the machines that run them declare.";
    };
  };

  config = {
    assertions =
      [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Pyroscope service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
        }
        {
          assertion = mesh.enable || (!cfg.replicas.enable && cfg.gateway.id == null && cfg.collectors == {});
          message = "Pyroscope service ${unit} needs the mesh for replicas, an ingest gateway or collector peer grants.";
        }
        {
          assertion = ownedSettings == [];
          message = "idr.pyroscope.settings of service ${unit} sets ${lib.concatMapStringsSep " and " (lib.concatStringsSep ".") ownedSettings}: idr listens on every address, on idr.pyroscope.port.";
        }
        {
          assertion = lib.elem adminMode adminModes;
          message = "idr.pyroscope.settings.admin_server.mode of service ${unit} must be one of ${lib.concatStringsSep ", " adminModes}.";
        }
        {
          assertion = !adminServed || adminReachable;
          message = "idr.pyroscope.settings.admin_server of service ${unit}: with the admin server, http_listen_address must be an IP address and http_listen_port a port, where the health check and the collector find it.";
        }
        {
          assertion = !(adminServed && adminPort == cfg.port);
          message = "idr.pyroscope.settings.admin_server.http_listen_port of service ${unit} is idr.pyroscope.port, ${toString cfg.port}, on which Pyroscope already listens on every address.";
        }
        {
          assertion = wrongCollectors == [];
          message = "The sinks of the collectors ${lib.concatStringsSep ", " wrongCollectors} send profiles to service ${unit} on another port than its idr.pyroscope.port, ${toString cfg.port}.";
        }
      ]
      ++ lib.optionals replicas [
        {
          assertion = mesh.instanceName != null;
          message = "Pyroscope replicas of service ${unit} require a persistent mesh instance name.";
        }
        {
          assertion = lib.isString backend && !(lib.elem backend ["" "filesystem" "none"]);
          message = "idr.pyroscope.replicas of service ${unit} requires object storage in settings.storage.backend.";
        }
        {
          assertion = setting ["architecture_storage"] == "v2" && setting ["target"] == "all";
          message = "idr.pyroscope.replicas of service ${unit} requires architecture_storage = v2 and target = all.";
        }
        {
          assertion = lib.isInt count && count >= 3;
          message = "idr.pyroscope.replicas of service ${unit} requires settings.metastore.raft.bootstrap_expect_peers of at least three.";
        }
        {
          assertion = lib.all isPort internalPorts;
          message = "idr.pyroscope.replicas of service ${unit} needs explicit TCP ports in settings.memberlist.bind_port, settings.server.grpc_listen_port and settings.metastore.raft.bind_address.";
        }
        {
          assertion = lib.allUnique (internalPorts ++ [cfg.port] ++ lib.optional adminServed adminPort);
          message = "idr.pyroscope.replicas of service ${unit} needs distinct TCP ports for its internal listeners, HTTP API and admin server.";
        }
        {
          assertion = !discoversMetastore || !customRaftIdentity;
          message = "idr.pyroscope.replicas of service ${unit} needs explicit settings.metastore.raft.bootstrap_peers and settings.metastore.address when setting a Raft server ID or advertised address.";
        }
        {
          assertion = bootstrapPeers != [] || setting ["metastore" "raft" "auto_join"] == true;
          message = "idr.pyroscope.replicas of service ${unit} needs a nonempty Raft bootstrap list unless auto-joining an existing metastore.";
        }
        {
          assertion = localSettings == [] && !(lib.isList gossipAddresses && gossipAddresses != [] && lib.all loopback gossipAddresses);
          message = "idr.pyroscope.replicas of service ${unit} needs addresses reachable by its peers in its replica listeners and rings.";
        }
        {
          assertion = !(lib.elem "inmemory" ringStores);
          message = "idr.pyroscope.replicas of service ${unit} cannot use an in-memory ring.";
        }
      ];

    idr.pyroscope.settings = lib.mkMerge [
      {
        # Only the second storage architecture, without the idle components of
        # the first.
        architecture_storage = mkDefault "v2";
        # Each sink sends its tenant.
        multitenancy_enabled = mkDefault true;
        analytics.reporting_enabled = mkDefault false;
        show_banner = mkDefault false;
        # Operational routes, such as the object store's browser across
        # tenants, only on the workload's loopback.
        admin_server = {
          mode = mkDefault "exclusive";
          http_listen_address = mkDefault "127.0.0.1";
          http_listen_port = mkDefault 4042;
        };
        segment_writer.lifecycler.min_ready_duration = mkDefault "0s";
        metastore.min_ready_duration = mkDefault "0s";
        # The collector scrapes Pyroscope's own profiles. Pushed, they would
        # lack a tenant, which multitenancy refuses.
        self_profiling.disable_push = mkDefault true;
        # A query reaches back over, and spans, all that the store keeps,
        # whatever its retention.
        limits = {
          max_query_lookback = mkDefault "0s";
          max_query_length = mkDefault "0s";
        };
      }
      (lib.mkIf (!replicas) {
        # Pyroscope looks for IPv4 by default, which the mesh does not assign.
        server.grpc_listen_address = mkDefault "127.0.0.1";
        memberlist = {
          bind_addr = mkDefault ["127.0.0.1"];
          advertise_addr = mkDefault "127.0.0.1";
        };
        distributor.ring.instance_addr = mkDefault "127.0.0.1";
        overrides_exporter.ring.instance_addr = mkDefault "127.0.0.1";
        frontend.instance_addr = mkDefault "127.0.0.1";
        segment_writer.lifecycler.address = mkDefault "127.0.0.1";
      })
      (lib.mkIf replicas {
        target = mkDefault "all";
        server = {
          grpc_listen_address = mkDefault "::";
          grpc_listen_port = mkDefault 9095;
        };
        memberlist = {
          bind_addr = mkDefault ["::"];
          bind_port = mkDefault 7946;
          rejoin_interval = mkDefault "5s";
        };
        distributor.ring = {
          instance_interface_names = mkDefault ["idr-mesh"];
          instance_enable_ipv6 = mkDefault true;
        };
        overrides_exporter.ring = {
          instance_interface_names = mkDefault ["idr-mesh"];
          instance_enable_ipv6 = mkDefault true;
        };
        frontend = {
          instance_interface_names = mkDefault ["idr-mesh"];
          instance_enable_ipv6 = mkDefault true;
        };
        segment_writer.lifecycler = {
          interface_names = mkDefault ["idr-mesh"];
          enable_inet6 = mkDefault true;
          ring.replication_factor = mkDefault 3;
          unregister_on_shutdown = mkDefault true;
          # A failed writer must not withdraw the surviving replicas from DNS.
          readiness_check_ring_health = mkDefault false;
        };
        metastore.raft = {
          bind_address = mkDefault "[::]:9099";
          bootstrap_expect_peers = mkDefault 3;
          auto_join = mkDefault false;
        };
      })
    ];

    idr.secrets-used = rendered.secrets ++ lib.optional replicas cfg.replicas.psk;
    # Pyroscope reads its configuration when it starts, so a changed secret
    # restarts it.
    idr.secrets-restarts = rendered.restartTargets;

    # The settings as Pyroscope reads them, with `secret` in place of each
    # secret.
    configData."pyroscope.json".source = checked;

    process.argv =
      if replicas
      then [launcher "run" pyroscope (lib.getExe' pkgs.iproute2 "ip") configFile mesh.id (toString grpcPort) (toString raftPort)] ++ lib.optional discoversMetastore voters
      else [pyroscope "-config.file=${configFile}"];

    systemd.service = {
      description = "Pyroscope profile store ${unit}";
      serviceConfig =
        {
          ExecStartPre = [(rendered.render configFile)];
          # The start ends when Pyroscope answers or has gone. A limit would
          # stop one that restores a large metastore and start it over.
          TimeoutStartSec = "infinity";
          User = instance;
          StateDirectory = instance;
          StateDirectoryMode = "0700";
          WorkingDirectory = state;
          RuntimeDirectory = [instance];
          LoadCredential = rendered.credentials;
          # Pyroscope lists the namespace's interfaces, and logs a warning for
          # each of its components that cannot.
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        }
        // (
          if replicas
          then {
            Type = "notify";
            # The launcher reports its wait for peers, and the readiness
            # monitor the startup check.
            NotifyAccess = "all";
            # The mesh reloads the unit when the recorded voters change. The
            # running replicas thus restore a lost record at once, before new
            # ones could form a cluster of their own.
            ExecReload = lib.mkIf proposesVoters "+${lib.getExe' systemdPackage "systemctl"} start --no-block ${unit}-voters.service";
          }
          else {
            Type = "exec";
            ExecStartPost = top.idr-lib.waitForHttp pkgs "Pyroscope" "http://${authority}/ready";
          }
        );
    };

    # Only root proposes shared values, so the preset's dynamic user does not
    # fit.
    idr.preset.units = lib.mkIf proposesVoters {voters.enable = false;};
    systemd.services = lib.mkIf proposesVoters {
      voters = {
        description = "Propose the metastore voters of ${unit}";
        wantedBy = ["${unit}.service"];
        partOf = ["${unit}.service"];
        after = ["idr-mesh-netns@${unit}.service" "idr-mesh-prepare@${unit}.service"];
        unitConfig = {
          RequiresMountsFor = hostState;
          # A start for a lost record must not fail for the starts before it.
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          ExecStart = "${launcher} propose ${config.systemd.lib.escapeSystemdExecArgs [hostState raftDir mesh.sharedDirectory mesh.id voters count unit]}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    };

    idr.network.restartOnAddressChange = lib.mkIf replicas (mkDefault true);
    idr.mesh = lib.mkMerge [
      (lib.mkIf mesh.enable {
        healthChecks.ready.http = {
          host = operational.address;
          inherit (operational) port;
          path = "/ready";
        };
      })
      (lib.mkIf replicas {
        shared = lib.optional discoversMetastore voters;
        startupCheck = [launcher "started" "http://${authority}"];
        rolling.enable = mkDefault true;
        instanceName = mkDefault {generate = true;};
        peers.${mesh.id} = {
          inherit (cfg.replicas) psk;
          inbound = top.idr-lib.portRules (map (port: {
            proto = "tcp";
            inherit port;
          }) (lib.filter isPort internalPorts));
        };
      })
    ];

    # The collector reaches the whole port, which on the admin server
    # carries no API.
    idr.telemetry = {
      metrics.pyroscope = {
        format = "prometheus";
        tcp = {inherit (operational) address port;};
      };
      profiles.pyroscope.tcp = {inherit (operational) address port;};
    };
  };
}
