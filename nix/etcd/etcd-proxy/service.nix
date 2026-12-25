top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.etcd.proxy;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  coordinates = endpoint:
    if endpoint.local != null
    then endpoint.local
    else endpoint.host;
  onHost = endpoint: coordinates endpoint != null;
  hosts = lib.filterAttrs (_: onHost) cfg.endpoints;
  services = lib.filterAttrs (_: endpoint: !onHost endpoint) cfg.endpoints;
  upstreams =
    lib.mapAttrsToList (_: endpoint: let
      inherit (coordinates endpoint) cluster member;
    in
      cfg.localMembers."${cluster}@${member}" or "http://${top.idr-lib.normalizeHost endpoint.host.serverAddress}:${toString endpoint.host.clientPort}")
    hosts
    # The name leads to the ready instances, and each new connection
    # resolves it again.
    ++ lib.mapAttrsToList (id: endpoint: "http://${id}.mesh:${toString endpoint.port}") services;
in {
  _class = "service";
  key = toString ./service.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    # Not modules.service.mesh, which would make every proxy a mesh workload.
    (lib.modules.importApply ../../mesh/service-module.nix top)
  ];

  options.idr.etcd.proxy = {
    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix {};
      defaultText = "pkgs.etcd with gRPC proxy patches";
      description = "etcd package to use.";
    };
    port = mkOption {
      type = types.port;
      default = 2379;
      description = "Port on which the proxy serves the namespaces that `idr.network.links` admits, over HTTP.";
    };
    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Additional arguments to etcd grpc-proxy start.";
    };
    endpoints = mkOption {
      # The attribute names decide on namespaces, which a value can refer to.
      type = types.lazyAttrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          host = mkOption {
            type = types.nullOr (import ../admission/endpoint-type.nix {inherit lib top;});
            default = null;
            description = "A member that runs on a host, as its `endpoint` exports it. The proxy then runs outside the mesh. Null for a mesh service.";
          };
          local = mkOption {
            type = types.nullOr (types.submodule {
              options = lib.genAttrs ["cluster" "member"] (name:
                mkOption {
                  type = types.strMatching "[A-Za-z0-9_.-]+";
                  description = "The ${name}'s name.";
                });
            });
            default = null;
            description = "A member on this machine, as its `localEndpoint` exports it.";
          };
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            example = lib.literalExpression ''{ sopsFile = ./etcd-client.enc.json; key = "psk"; }'';
            description = "WireGuard preshared key between the proxy and this mesh service. Give a source that both machines can read, for `module`. Null for a host member.";
          };
          port = mkOption {
            type = types.port;
            default = 2379;
            description = "Client port of this mesh service.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import this in the etcd service that the endpoint names. It declares the proxy as a mesh peer with the same PSK, and lets it connect to the client port.";
          };
        };
        config.module = {
          imports = [mesh.peers.${name}.module];
          idr.mesh.peers.${mesh.id}.inbound.etcd-proxy = {
            proto = "tcp";
            inherit (config) port;
          };
        };
      }));
      description = "Upstream members of one cluster, by member name for members on hosts or by mesh service ID, which covers all its instances.";
    };
    localMembers = mkOption {
      type = types.attrsOf types.str;
      default = {};
      internal = true;
      description = "URLs of the host members on this machine, by `<cluster>@<member>`. The machine sets them and links the proxy to those in `endpoints`.";
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.endpoints != {} && (hosts == {} || services == {}) && lib.length (lib.attrNames services) <= 1;
        message = "idr.etcd.proxy.endpoints of ${unit} needs either members on hosts or one mesh service.";
      }
      {
        assertion = lib.length (lib.unique (lib.mapAttrsToList (_: endpoint: (coordinates endpoint).cluster) hosts)) <= 1;
        message = "The members in idr.etcd.proxy.endpoints of ${unit} belong to different clusters. Use a proxy for each.";
      }
      {
        assertion = lib.all (endpoint: endpoint.host == null || endpoint.local == null) (lib.attrValues hosts);
        message = "An endpoint in idr.etcd.proxy.endpoints of ${unit} takes either a member's endpoint or its localEndpoint.";
      }
      {
        assertion = lib.all (endpoint: endpoint.psk == null) (lib.attrValues hosts);
        message = "idr.etcd.proxy.endpoints of ${unit} sets a psk for a member on a host. Only a mesh service takes one.";
      }
      {
        # It would have to register in etcd before it can reach etcd.
        assertion = hosts == {} || !mesh.enable;
        message = "The etcd proxy ${unit} reaches members on hosts and must not depend on the mesh: remove its idr.mesh.id.";
      }
      {
        assertion = services == {} || mesh.enable;
        message = "The etcd proxy ${unit} needs an idr.mesh.id to reach a mesh service.";
      }
    ];

    idr.mesh.peers = lib.mapAttrs (_: endpoint: {inherit (endpoint) psk;}) services;
    idr.network.join = lib.mkIf (hosts != {}) unit;
    idr.telemetry.metrics.etcd-proxy = {
      format = "prometheus";
      tcp = {
        inherit (cfg) port;
        path = "/proxy/metrics";
      };
    };

    process.argv =
      [
        "${cfg.package}/bin/etcd"
        "grpc-proxy"
        "start"
        "--endpoints"
        (lib.concatStringsSep "," upstreams)
        "--listen-addr"
        "[::]:${toString cfg.port}"
        # The proxy's own health check connects to it as well, where its
        # .link.idr name does not resolve.
        "--advertise-client-url"
        "http://[${config.idr.network.localAddresses.ipv6}]:${toString cfg.port}"
        # A member that loses its power or network closes no connection. Give
        # it up soon, not when TCP does.
        "--dial-keepalive-time=10s"
        "--dial-keepalive-timeout=5s"
      ]
      ++ cfg.extraArgs;
    systemd.service = {
      description = "etcd gRPC proxy ${unit}";
      stopIfChanged = false;
      serviceConfig = {
        Type = "notify";
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
