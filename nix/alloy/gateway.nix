# The gateway of a backend for the collectors: an Envoy sub-service, linked
# to the backend's instance on its machine, that takes only the collectors'
# pushes. Its listeners stand for tenants: each accepts only writes to its
# tenant, and a collector reaches only the
# listeners of its own sinks' tenants.
{
  top,
  # The backend's options are idr.<kind>.
  kind,
  # The request paths of the pushes, which come as POST.
  paths,
  # Whether the pushes are gRPC, which the backend takes over HTTP/2.
  grpc ? false,
  # The backend's port for the pushes, from its options.
  port,
  # The check of the backend's readiness through the link, from its options,
  # as one protocol of idr.mesh.healthChecks.<name> without the host.
  ready ? backend: {
    http = {
      port = port backend;
      path = "/ready";
    };
  },
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.${kind}.gateway;
  backend = config.idr.mesh;
  pushPort = port config.idr.${kind};
  check = ready config.idr.${kind};
  protocol = lib.head (lib.attrNames check);
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
  listeners = lib.concatMap (collector: collector.listeners) (lib.attrValues cfg.collectors);
  tenants = lib.mapAttrs (_: same: lib.unique (map (listener: listener.tenant) same)) (lib.groupBy (listener: toString listener.port) listeners);
  ambiguous = lib.filterAttrs (_: names: lib.length names > 1) tenants;
  bypassing = lib.filter (peer: backend.peers ? ${peer}) (lib.attrNames cfg.collectors);
  name = port: "tenant-${port}";
  # Preserve queued data while the collector and gateway disagree after a rollout.
  routes = port: names: let
    tenant = lib.head names;
    matchPush = path:
      {
        inherit path;
        headers = [
          {
            name = ":method";
            string_match.exact = "POST";
          }
        ];
      }
      // lib.optionalAttrs grpc {grpc = {};};
  in {
    name = name port;
    request_headers_to_add = [
      {
        header = {
          key = "X-Scope-OrgID";
          value = tenant;
        };
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }
    ];
    virtual_hosts = [
      {
        name = "pushes";
        domains = ["*"];
        routes =
          lib.concatMap (path: let
            push = matchPush path;
          in [
            {
              match =
                push
                // {
                  headers =
                    push.headers
                    ++ [
                      {
                        name = "x-scope-orgid";
                        string_match.exact = tenant;
                      }
                    ];
                };
              # The collector's own timeouts and retries apply.
              route = {
                cluster = "backend";
                timeout = "0s";
              };
            }
            {
              match = push;
              direct_response.status = 503;
            }
          ])
          paths;
      }
    ];
  };
in {
  options.idr.${kind}.gateway = {
    id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      example = "10c100000011";
      description = ''
        Mesh ID of the gateway that takes the collectors' pushes in place of
        the backend; null for none, when the collectors reach the backend's
        API directly. The gateway is the sub-service `gateway`, an Envoy
        service, linked to the backend's instance on its machine. It takes
        only the pushes of the sinks that name it, each on the sink's port, to
        the sink's tenant, and the backend takes no collectors other than
        through it. Envoy's settings are those of `services.gateway`.
      '';
    };
    collectors = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secretSource;
            description = "Source of the PSK of the collectors and the gateway.";
          };
          listeners = mkOption {
            type = types.listOf (types.submodule {
              options = {
                port = mkOption {
                  type = types.port;
                  description = "The gateway's port that the collectors send to.";
                };
                tenant = mkOption {
                  type = types.str;
                  description = "The tenant that the gateway sets on what reaches the port.";
                };
              };
            });
            default = [];
            description = "The ports that the collectors send to, with their tenants.";
          };
        };
      });
      default = {};
      internal = true;
      visible = false;
      description = "The collectors that send through the gateway, by the mesh ID that connects, as the sink modules of their machines declare them.";
    };
  };

  config = lib.mkIf (cfg.id != null) {
    assertions = [
      {
        assertion = cfg.id != backend.id;
        message = "idr.${kind}.gateway.id of the service with mesh ID ${backend.id} must be another mesh ID than the backend's own.";
      }
      {
        assertion = ambiguous == {};
        message = "idr.${kind}.gateway of the service with mesh ID ${backend.id}: each port of the gateway takes one tenant, but the collectors' sinks send ${lib.concatStringsSep "; " (lib.mapAttrsToList (port: names: "to ${lib.concatStringsSep " and " names} on port ${port}") ambiguous)}. Give each tenant a port of its own.";
      }
      {
        assertion = bypassing == [];
        message = "idr.${kind}.gateway of the service with mesh ID ${backend.id}: the collectors ${lib.concatStringsSep ", " bypassing} send through the gateway, and must not be peers of the backend too.";
      }
    ];

    idr.mesh.peers.${cfg.id} = {
      link = true;
      inbound = map tcp (lib.unique [pushPort check.${protocol}.port]);
    };

    services.gateway = {
      imports = [top.self.modules.service.envoy];
      idr.mesh = {
        inherit (cfg) id;
        inherit (backend) etcd;
        peers =
          {${backend.id}.link = true;}
          // lib.mapAttrs (_: collector: {
            inherit (collector) psk;
            inbound = map (listener: tcp listener.port) collector.listeners;
          })
          cfg.collectors;
        # A link always counts as ready, so the gateway is ready only while
        # its backend answers, and the collectors send to the other gateways.
        healthChecks.backend.${protocol} = check.${protocol} // {host = "${backend.id}.mesh";};
      };
      idr.envoy.resources = import ./gateway-resources.nix {inherit lib;} {
        routesByPort = lib.mapAttrs routes tenants;
        backendId = backend.id;
        backendPort = pushPort;
        upstreamProtocol =
          if grpc
          then "explicit_http_config"
          else null;
      };
    };
  };
}
