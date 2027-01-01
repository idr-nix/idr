# What idr.pyroscope becomes, and the mistakes that evaluation refuses.
# Evaluated only, but for Pyroscope's own check of the settings, which the
# machines are built with, and promtool's tests of the alerts.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    machine = modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              system.stateVersion = "26.11";
              networking.hostName = lib.mkDefault "pyroscope-test";
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf password";
                };
              };
            }
          ]
          ++ modules;
      })
      .config;
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);

    # The fleet's collector, whose sink sends profiles to Pyroscope's port or
    # to another one.
    alloyId = "cccccccccccc";
    collector = port: {
      imports = [top.self.modules.nixos.alloy];
      system.services.alloy = {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = alloyId;
        idr.alloy.sinks.profiles = {
          kind = "pyroscope";
          id = "aaaaaaaaaaaa";
          psk.exec = "printf psk";
          inherit port;
        };
        idr.alloy.routes = [
          {
            signals = ["profiles"];
            to = ["profiles"];
          }
        ];
      };
    };
    collecting = hostName: port: machine [(collector port) {networking.hostName = hostName;}];
    edge = collecting "edge" 4040;
    core = collecting "core" 4041;
    sinks = configurations:
      top.idr-lib.alloy.sinkModules {
        service = "alloy";
        sink = "profiles";
      } (lib.mapAttrs (_: config: {inherit config;}) configurations);
    store = extra: {
      system.services.pyroscope = {
        imports = [top.self.modules.service.pyroscope extra];
        idr.mesh.id = "aaaaaaaaaaaa";
      };
    };
    # A runtime secret reference, as idr.secrets gives.
    secret = name: {
      path = "/run/test-secrets/${name}";
      group = "root";
      reloadTarget = "test-${name}-reload.target";
      restartTarget = "test-${name}-restart.target";
    };

    service = config: config.system.services.pyroscope;
    checked = config: (service config).configData."pyroscope.json".source;
    text = config: builtins.unsafeDiscardStringContext (builtins.readFile (checked config));
    settings = config: builtins.fromJSON (text config);
    serviceConfig = config: config.systemd.services.pyroscope.serviceConfig;
    workload = name: "/run/idr-mesh-netns/${name}/namespace";

    # A single instance beside the collector, which takes the sink modules of
    # its own machine and of another one.
    single = machine [
      (collector 4040)
      ({config, ...}:
        store {
          imports = sinks {
            inherit edge;
            single = config;
          };
          idr.pyroscope.settings.limits.retention_period = "14d";
        })
    ];
    inventory = single.system.services.alloy.idr.telemetry.collector.inventory;
    pullProxy = let
      found = lib.filter (lib.hasPrefix "idr-telemetry-pull-pyroscope-4042-") (lib.attrNames single.systemd.services);
    in
      assert lib.length found == 1; single.systemd.services.${lib.head found};

    withSecret = machine [
      (store {
        idr.pyroscope.settings.storage = {
          backend = "s3";
          s3 = {
            endpoint = "objects.example.test:9000";
            bucket_name = "profiles";
            access_key_id = "pyroscope";
            secret_access_key = secret "s3";
          };
        };
      })
    ];

    # The admin server elsewhere, and none.
    moved = machine [
      (store {
        idr.pyroscope.settings.admin_server = {
          http_listen_address = "::";
          http_listen_port = 4043;
        };
      })
    ];
    shared = machine [(store {idr.pyroscope.settings.admin_server.mode = "disabled";})];

    replicated = {
      idr.pyroscope.replicas = {
        enable = true;
        psk = secret "replica-psk";
      };
    };
    withReplicas = extra: machine [(store {imports = [replicated extra];})];
    objectStorage = {
      idr.pyroscope.settings.storage = {
        backend = "s3";
        s3 = {
          endpoint = "b2b2b2b2b2b2.mesh:7070";
          bucket_lookup_type = "path-style";
          bucket_name = "profiles";
          insecure = true;
          access_key_id = "public-test-access";
          secret_access_key = secret "s3";
        };
      };
    };
    replica = withReplicas objectStorage;
    replicaMesh = (service replica).idr.mesh;
    replicaSettings = settings replica;
    explicitPeers = {
      idr.pyroscope.settings.metastore = {
        address = "node.example:9095";
        raft.bootstrap_peers = ["node.example:9099"];
      };
    };

    # A replica on a machine with a collector, beside a single instance with
    # overrides and a replica whose metastore can be outside the mesh service.
    monitored = machine [
      (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
      (store {imports = [replicated objectStorage ./alert-tests.nix];})
      {
        system.services = {
          adjusted = {
            imports = [top.self.modules.service.pyroscope];
            idr.mesh.id = "bbbbbbbbbbbb";
            idr.telemetry.alerts.idr-pyroscope.rules = {
              IdrPyroscopeQueriesFailing.for = "30m";
              IdrPyroscopeQueriesSlow.enable = false;
            };
          };
          explicit = {
            imports = [top.self.modules.service.pyroscope replicated objectStorage explicitPeers];
            idr.mesh.id = "dddddddddddd";
          };
        };
      }
    ];
    monitoredSources = monitored.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
    # The groups as the rulers get them, with their enabled rules.
    alertGroupsOf = lib.mapAttrs (_: source: lib.filterAttrs (name: _: lib.hasPrefix "idr-pyroscope" name) source.alerts);
    alertGroups = alertGroupsOf monitoredSources;
    alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) alertGroups.${source}.idr-pyroscope.group.rules);
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};

    refusing = extra: machine [(store extra)];
  in {
    checks.pyroscope-evaluation =
      # The rendered settings: the module's defaults, beside the operator's,
      # and the port that the module owns. The state stays at Pyroscope's
      # paths, below the working directory.
      assert settings single
      == {
        architecture_storage = "v2";
        multitenancy_enabled = true;
        analytics.reporting_enabled = false;
        show_banner = false;
        admin_server = {
          mode = "exclusive";
          http_listen_address = "127.0.0.1";
          http_listen_port = 4042;
        };
        server = {
          http_listen_port = 4040;
          grpc_listen_address = "127.0.0.1";
        };
        memberlist = {
          bind_addr = ["127.0.0.1"];
          advertise_addr = "127.0.0.1";
        };
        distributor.ring.instance_addr = "127.0.0.1";
        overrides_exporter.ring.instance_addr = "127.0.0.1";
        frontend.instance_addr = "127.0.0.1";
        segment_writer.lifecycler = {
          address = "127.0.0.1";
          min_ready_duration = "0s";
        };
        metastore.min_ready_duration = "0s";
        self_profiling.disable_push = true;
        limits = {
          max_query_lookback = "0s";
          max_query_length = "0s";
          retention_period = "14d";
        };
      };
      assert (service single).idr.stateDirectories.default == "/var/lib/private/pyroscope-pyroscope";
      assert let
        unit = serviceConfig single;
      in
        unit.Type
        == "exec"
        && unit.TimeoutStartSec == "infinity"
        && unit.DynamicUser
        && unit.StateDirectory == "pyroscope-pyroscope"
        && unit.WorkingDirectory == "/var/lib/pyroscope-pyroscope"
        && lib.elem "pyroscope-pyroscope" (lib.toList unit.RuntimeDirectory)
        && unit.UMask == "0077"
        && unit.LoadCredential == []
        && lib.any (lib.hasSuffix " /run/pyroscope-pyroscope/config.json") unit.ExecStartPre
        && lib.hasInfix "-config.file=/run/pyroscope-pyroscope/config.json" (toString unit.ExecStart)
        && lib.hasSuffix " http://127.0.0.1:4042/ready" unit.ExecStartPost;
      assert (service single).idr.mesh.healthChecks.ready.http
      == {
        host = "127.0.0.1";
        port = 4042;
        path = "/ready";
        status = 200;
        tls = false;
      };
      # Its own telemetry, from the admin server, where the collector reaches
      # it through a proxy in Pyroscope's namespace.
      assert (service single).idr.telemetry.metrics.pyroscope.tcp.port == 4042;
      assert lib.hasSuffix ":4042" inventory.sources.pyroscope.metrics.pyroscope.address;
      assert lib.hasSuffix ":4042" inventory.sources.pyroscope.profiles.pyroscope.address;
      assert pullProxy.serviceConfig.IPAddressAllow == "127.0.0.1" && lib.hasInfix "/systemd-socket-proxyd " pullProxy.serviceConfig.ExecStart;
      assert pullProxy.serviceConfig.NetworkNamespacePath == workload "pyroscope";
      # Two machines' collectors, merged; only their sink modules make
      # Pyroscope reachable.
      assert (service single).idr.pyroscope.collectors == {${alloyId}.ports = [4040];};
      assert lib.attrNames (service single).idr.mesh.peers == [alloyId];
      assert (service shared).idr.mesh.peers == {};
      assert failed single == [];
      # A secret: a credential of the unit, and `secret` in the settings that
      # Pyroscope checked.
      assert (settings withSecret).storage.s3.secret_access_key == "secret";
      assert !(lib.hasInfix "test-secrets" (text withSecret));
      assert let
        credentials = (serviceConfig withSecret).LoadCredential;
      in
        lib.length credentials == 1 && lib.hasSuffix ":/run/test-secrets/s3" (lib.head credentials);
      assert map (used: used.path) (service withSecret).idr.secrets-used == ["/run/test-secrets/s3"];
      assert (service withSecret).idr.secrets-restarts == ["test-s3-restart.target"];
      assert failed withSecret == [];
      assert failed replica == [];
      assert replicaSettings.target == "all";
      assert replicaMesh.shared == ["pyroscope-voters"];
      assert lib.hasInfix " propose " (toString replica.systemd.services.pyroscope-voters.serviceConfig.ExecStart);
      # Only the worker runs as root.
      assert (serviceConfig replica).DynamicUser && !(replica.systemd.services.pyroscope-voters.serviceConfig.DynamicUser or false);
      assert let
        manual = withReplicas explicitPeers;
      in
        (service manual).idr.mesh.shared == [] && !(manual.systemd.services ? pyroscope-voters);
      assert replicaSettings.server
      == {
        http_listen_port = 4040;
        grpc_listen_address = "::";
        grpc_listen_port = 9095;
      };
      assert replicaSettings.memberlist
      == {
        bind_addr = ["::"];
        bind_port = 7946;
        advertise_port = 7946;
        join_members = ["dns+aaaaaaaaaaaa.mesh:7946"];
        rejoin_interval = "5s";
      };
      assert lib.all (ring: ring.instance_enable_ipv6 && ring.instance_interface_names == ["idr-mesh"]) [
        replicaSettings.distributor.ring
        replicaSettings.overrides_exporter.ring
        replicaSettings.frontend
      ];
      assert replicaSettings.metastore.raft
      == {
        bind_address = "[::]:9099";
        auto_join = false;
        bootstrap_expect_peers = 3;
      };
      assert let
        writer = replicaSettings.segment_writer.lifecycler;
      in
        writer.enable_inet6
        && writer.interface_names == ["idr-mesh"]
        && writer.ring.replication_factor == 3
        && writer.unregister_on_shutdown
        && !writer.readiness_check_ring_health;
      assert replicaSettings.storage.s3.secret_access_key == "secret";
      assert lib.attrNames replicaMesh.peers == ["aaaaaaaaaaaa"];
      assert replicaMesh.peers.aaaaaaaaaaaa.psk.path == "/run/test-secrets/replica-psk";
      assert replicaMesh.peers.aaaaaaaaaaaa.activeInbound
      == [
        {
          proto = "tcp";
          port = 7946;
        }
        {
          proto = "tcp";
          port = 9095;
        }
        {
          proto = "tcp";
          port = 9099;
        }
      ];
      assert lib.sort builtins.lessThan (map (used: used.path) (service replica).idr.secrets-used)
      == ["/run/test-secrets/replica-psk" "/run/test-secrets/s3"];
      assert replicaMesh.rolling.enable && !((service single).idr.mesh.rolling.enable);
      assert lib.elem "idr-mesh-drain@pyroscope.service" replica.systemd.services.pyroscope.wants;
      assert replicaMesh.healthChecks == (service single).idr.mesh.healthChecks;
      assert (serviceConfig replica).Type == "notify" && (serviceConfig replica).NotifyAccess == "all" && replicaMesh.startupCheck != [];
      assert let
        movedReplica = withReplicas {
          idr.pyroscope.settings = {
            memberlist.bind_port = 17946;
            server.grpc_listen_port = 19095;
            metastore.raft.bind_address = "[::]:19099";
          };
        };
      in
        (service movedReplica).idr.mesh.peers.aaaaaaaaaaaa.activeInbound
        == [
          {
            proto = "tcp";
            port = 17946;
          }
          {
            proto = "tcp";
            port = 19095;
          }
          {
            proto = "tcp";
            port = 19099;
          }
        ];
      assert refuses (withReplicas {}) "requires object storage";
      assert refuses (withReplicas {idr.pyroscope.settings.storage.backend = "filesystem";}) "requires object storage";
      assert refuses (withReplicas {idr.pyroscope.settings.target = "metastore";}) "requires architecture_storage = v2 and target = all";
      assert refuses (withReplicas {idr.pyroscope.settings.metastore.raft.bootstrap_expect_peers = 1;}) "bootstrap_expect_peers of at least three";
      assert refuses (withReplicas {idr.pyroscope.settings.memberlist.bind_port = 9095;}) "needs distinct TCP ports";
      assert refuses (withReplicas {idr.pyroscope.settings.admin_server.http_listen_port = 9095;}) "needs distinct TCP ports";
      assert refuses (withReplicas {idr.pyroscope.settings.metastore.raft.server_id = "replica-a";}) "needs explicit settings.metastore.raft.bootstrap_peers and settings.metastore.address";
      assert refuses (withReplicas {idr.pyroscope.settings.metastore.raft.bootstrap_peers = [];}) "needs a nonempty Raft bootstrap list";
      assert refuses (withReplicas {idr.pyroscope.settings.server.grpc_listen_address = "127.0.0.1";}) "needs addresses reachable by its peers";
      assert refuses (withReplicas {idr.pyroscope.settings.segment_writer.lifecycler.ring.kvstore.store = "inmemory";}) "cannot use an in-memory ring";
      # The health check, the start and the collector follow the admin
      # server, or the API's port without one.
      assert (service moved).idr.mesh.healthChecks.ready.http.port == 4043;
      assert (service moved).idr.mesh.healthChecks.ready.http.host == "127.0.0.1";
      assert (service moved).idr.telemetry.profiles.pyroscope.tcp.port == 4043;
      assert lib.hasSuffix " http://127.0.0.1:4043/ready" (serviceConfig moved).ExecStartPost;
      assert (service shared).idr.mesh.healthChecks.ready.http.port == 4040;
      assert (service shared).idr.telemetry.metrics.pyroscope.tcp
      == {
        address = "127.0.0.1";
        port = 4040;
        path = "/metrics";
        tls = null;
        interval = "60s";
        unit = null;
      };
      assert lib.hasSuffix " http://127.0.0.1:4040/ready" (serviceConfig shared).ExecStartPost;
      assert failed moved == [] && failed shared == [];
      # An omitted mode is Pyroscope's own default, without the admin server.
      assert failed (refusing {idr.pyroscope.settings.admin_server.mode = null;}) == [];
      # Refused.
      assert refuses (refusing {idr.pyroscope.settings.server.http_listen_port = 5000;}) "idr.pyroscope.settings of service pyroscope sets server.http_listen_port: idr listens on every address, on idr.pyroscope.port.";
      assert refuses (refusing {idr.pyroscope.settings.admin_server.mode = "separate";}) "idr.pyroscope.settings.admin_server.mode of service pyroscope must be one of disabled, additional, exclusive.";
      assert refuses (refusing {idr.pyroscope.settings.admin_server.http_listen_address = "localhost";}) "with the admin server, http_listen_address must be an IP address";
      assert refuses (refusing {idr.pyroscope.port = 4042;}) "idr.pyroscope.settings.admin_server.http_listen_port of service pyroscope is idr.pyroscope.port, 4042, on which Pyroscope already listens on every address.";
      assert refuses (refusing {imports = sinks {inherit core;};}) "The sinks of the collectors ${alloyId} send profiles to service pyroscope on another port than its idr.pyroscope.port, 4040.";
      assert refuses (refusing {imports = sinks {inherit edge core;};}) "The sinks of the collectors ${alloyId} send profiles to service pyroscope on another port than its idr.pyroscope.port, 4040.";
      # Pyroscope's own alerts, and the label that they select, only where a
      # collector runs.
      assert !lib.any (lib.hasPrefix "idr-pyroscope") (lib.attrNames (service replica).idr.telemetry.alerts);
      assert !((service replica).idr.telemetry.labels ? idr_pyroscope_cluster);
      # Only replicas that elect a leader among themselves miss one.
      assert lib.mapAttrs (_: lib.attrNames) {inherit (alertGroups) pyroscope adjusted explicit;}
      == {
        pyroscope = ["idr-pyroscope" "idr-pyroscope-metastore-aaaaaaaaaaaa"];
        adjusted = ["idr-pyroscope"];
        explicit = ["idr-pyroscope"];
      };
      assert monitoredSources.pyroscope.labels.idr_pyroscope_cluster == "aaaaaaaaaaaa";
      assert !lib.any (source: monitoredSources.${source}.labels ? idr_pyroscope_cluster) ["adjusted" "explicit"];
      # The name that the rules select as the endpoint.
      assert lib.attrNames monitoredSources.pyroscope.metrics == ["pyroscope"];
      # A ruler takes the group from single instances and replicas only if it
      # is equal.
      assert (alertGroupsOf inventory.sources).pyroscope == {inherit (alertGroups.pyroscope) idr-pyroscope;};
      assert promql.tested "pyroscope" (service monitored) alertGroups.pyroscope;
      # An operator's definitions replace the defaults.
      assert (alertRules "adjusted").IdrPyroscopeQueriesFailing.for == "1800s";
      assert lib.attrNames (alertRules "adjusted") == lib.remove "IdrPyroscopeQueriesSlow" (lib.attrNames (alertRules "pyroscope"));
        pkgs.runCommand "pyroscope-evaluation" {alerts = promql.verification monitored;} ''
          # Pyroscope accepted the settings that the machines run with.
          test -s ${checked single}
          test -s ${checked withSecret}
          test -s ${checked replica}
          test -x ${lib.head (service replica).process.argv}
          touch "$out"
        '';
  };
}
