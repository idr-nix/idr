top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.idr.weaviate;
  inherit (cfg) cluster;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  port = import ./port.nix {
    inherit lib unit;
    inherit (cfg) settings;
  };
  gossip = port "CLUSTER_GOSSIP_BIND_PORT" 7946;
  data = port "CLUSTER_DATA_BIND_PORT" (gossip + 1);
  raft = port "RAFT_PORT" 8300;
  rpc = port "RAFT_INTERNAL_RPC_PORT" 8301;
  ports = lib.filter (p: p != null) [
    cfg.port
    cfg.grpcPort
    (config.idr.telemetry.metrics.weaviate.tcp.port or null)
    (config.idr.telemetry.profiles.weaviate.tcp.port or null)
    gossip
    data
    raft
    rpc
  ];
  owned = [
    "CLUSTER_HOSTNAME"
    "CLUSTER_BIND_ADDR"
    "CLUSTER_ADVERTISE_ADDR"
    "CLUSTER_ADVERTISE_PORT"
    "CLUSTER_IN_LOCALHOST"
    "CLUSTER_JOIN"
    "RAFT_JOIN"
    "RAFT_BOOTSTRAP_EXPECT"
    "IDR_WEAVIATE_CLUSTER"
  ];
  conflicts = lib.filter (key: cfg.settings ? ${key}) owned;
  value = "weaviate-voters";
  parameters = pkgs.writeText "weaviate-cluster.json" (builtins.toJSON {
    inherit gossip raft;
    inherit (cluster) voters;
    inherit (mesh) id;
    file = "${value}.json";
    directory = mesh.sharedDirectory;
    ip = lib.getExe' pkgs.iproute2 "ip";
    ss = lib.getExe' pkgs.iproute2 "ss";
    install = lib.getExe' pkgs.coreutils "install";
    sync = lib.getExe' pkgs.coreutils "sync";
  });
  bootstrap = toString (pkgs.writers.writeNu "weaviate-bootstrap" (
    builtins.readFile ../mesh/own-address.nu + builtins.readFile ./cluster.nu + builtins.readFile ./bootstrap.nu
  ));
  tcp = port: {
    inherit port;
    proto = "tcp";
  };
in {
  _class = "service";
  key = toString ./cluster.nix;

  options.idr.weaviate.cluster = {
    enable = lib.mkEnableOption "a Weaviate cluster on the mesh";
    psk = mkOption {
      type = top.idr-lib.types.secret;
      description = "WireGuard preshared key shared by the cluster members.";
    };
    voters = mkOption {
      type = types.ints.between 3 2147483647;
      default = 3;
      description = "Number of initial Raft voters, fixed for the lifetime of the cluster. Later members join as non-voters.";
    };
  };

  config = lib.mkMerge [
    {
      systemd.service.serviceConfig.AmbientCapabilities = lib.optional (lib.any (p: p < 1024) ports) "CAP_NET_BIND_SERVICE";
      assertions = [
        {
          assertion = lib.allUnique ports;
          message = "Weaviate ${unit} needs distinct API, monitoring, gossip, data, Raft and internal RPC ports.";
        }
        {
          assertion = conflicts == [];
          message = "idr.weaviate.settings of ${unit} sets module-managed cluster settings: ${lib.concatStringsSep ", " conflicts}.";
        }
        {
          assertion = !cluster.enable || (mesh.enable && mesh.instanceName != null);
          message = "idr.weaviate.cluster of ${unit} requires a named mesh instance.";
        }
      ];
    }
    (mkIf (!cluster.enable) {
      systemd.service.environment = {
        CLUSTER_HOSTNAME = "node1";
        CLUSTER_BIND_ADDR = "::1";
        CLUSTER_ADVERTISE_ADDR = "::1";
        RAFT_JOIN = "node1:${toString raft}";
      };
    })
    (mkIf (cluster.enable && mesh.enable) {
      idr.network.restartOnAddressChange = mkDefault true;
      idr.mesh = {
        instanceName = mkDefault {generate = true;};
        shared = [value];
        peers.${mesh.id} = {
          inherit (cluster) psk;
          inbound = {
            gossip = tcp gossip;
            gossip-udp = {
              proto = "udp";
              port = gossip;
            };
            data = tcp data;
            raft = tcp raft;
            rpc = tcp rpc;
          };
        };
        startupCheck = [bootstrap "started" parameters];
        rolling = {
          enable = mkDefault true;
          maxConcurrency = mkDefault 1;
          restartCheck = mkDefault [bootstrap "restart" "${parameters}"];
        };
      };
      systemd.service = {
        environment = {
          IDR_WEAVIATE_CLUSTER = toString parameters;
          RAFT_BOOTSTRAP_EXPECT = toString cluster.voters;
        };
        serviceConfig.ExecStartPre = [
          "${bootstrap} reserve ${parameters}"
          "+${bootstrap} propose ${parameters}"
        ];
      };
    })
  ];
}
