# Reaches the clusters in etcd members on hosts through a gRPC proxy per
# cluster, in a private namespace that only the mesh agent is linked to.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mesh;
  proxied = lib.filterAttrs (_: cluster: cluster.endpoints != {}) cfg.etcd;
  unit = cluster: "idr-etcd-mesh-${cluster}";
  namespace = "idr-mesh-agent";
  port = 2379;
  machine = config.idr.network.addresses;
  # A proxy starts without its upstream. Stopping it after the agent lets the
  # agent still report the workloads that stop.
  local = [config.idr.network.prepareUnit] ++ map (cluster: "${unit cluster}.service") (lib.attrNames proxied);
in {
  key = toString ./etcd.nix;
  imports = [(lib.modules.importApply ../etcd/etcd-proxy/machine.nix top)];

  options.idr.mesh = {
    etcd = mkOption {
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options.endpoints = mkOption {
          # Its emptiness decides on services and namespaces, which a value
          # can refer to.
          type = types.lazyAttrsOf (types.submodule {
            options = {
              host = mkOption {
                type = types.raw;
                default = null;
                description = "The member's endpoint for this machine's client group.";
              };
              local = mkOption {
                type = types.raw;
                default = null;
                description = "A member on this machine, as its `localEndpoint` exports it.";
              };
            };
          });
          default = {};
          example = lib.literalExpression "{ alpha = member.clients.beta.endpoint; }";
          description = "Host members of the etcd cluster, by name, as their clients' `endpoint` exports them, or `localEndpoint` for a member on this machine. The machine then runs a private gRPC proxy for the cluster and sets `endpoint` itself. A machine uses either `endpoints` or `endpoint` for all its clusters.";
        };
        config.endpoint = lib.mkIf (config.endpoints != {}) "http://[${machine.${unit name}.ipv6}]:${toString port}";
      }));
    };
    etcdClient = mkOption {
      type = types.raw;
      internal = true;
      readOnly = true;
      description = "Completes a unit of the mesh that connects to the clusters.";
      default =
        if proxied == {}
        then config.idr.network.physical.units.client
        else
          definition:
            lib.mkMerge [
              definition
              {
                wants = local;
                after = local;
                serviceConfig = {
                  NetworkNamespacePath = "/run/idr-network/namespaces/${namespace}/namespace";
                };
              }
            ];
    };
  };

  config = lib.mkIf (cfg.enable && proxied != {}) {
    assertions = [
      {
        assertion = lib.attrNames proxied == lib.attrNames cfg.etcd;
        message = "The mesh agent reaches all clusters in idr.mesh.etcd either through endpoints or through endpoint. Set endpoints for ${lib.concatStringsSep ", " (lib.attrNames (removeAttrs cfg.etcd (lib.attrNames proxied)))} too.";
      }
    ];
    idr.network.namespaces.${namespace} = {};
    system.services = lib.mapAttrs' (name: cluster:
      lib.nameValuePair (unit name) {
        imports = [(lib.modules.importApply ../etcd/etcd-proxy/service.nix top)];
        idr.etcd.proxy = {
          inherit port;
          inherit (cluster) endpoints;
        };
        idr.network.links.${namespace}.inbound.grpc = {
          proto = "tcp";
          inherit port;
        };
      })
    proxied;
  };
}
