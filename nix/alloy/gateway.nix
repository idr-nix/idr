# The gateway of a backend for the collectors, which the modules of their
# sinks bring: an Envoy sub-service, linked to the backend's instance on its
# machine, that takes only the collectors' pushes. Its listeners stand for
# tenants: each accepts only writes to its tenant, and a collector reaches
# only the listeners of its own sinks' tenants.
{
  top,
  # The backend's options are idr.<kind>.
  kind,
}: {
  config,
  options,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  store = config.idr.${kind};
  cfg = store.gateway;
  backend = config.idr.mesh;
  httpReady.http = {
    inherit (store) port;
    path = "/ready";
  };
  # The request paths of the pushes, which come as POST, the port that takes
  # them, and the check of readiness through the link, as one protocol of
  # idr.mesh.healthChecks.<name> without the host.
  ingest = {
    # The push API and OTLP logs.
    loki = {
      paths = ["/loki/api/v1/push" "/otlp/v1/logs"];
      pushPort = store.port;
      check = httpReady;
    };
    # Prometheus remote write, which the collectors use for all metrics.
    mimir = {
      paths = ["/api/v1/push"];
      pushPort = store.port;
      check = httpReady;
    };
    # The push and ingest APIs, which the collectors forward profiles with.
    pyroscope = {
      paths = ["/push.v1.PusherService/Push" "/ingest"];
      pushPort = store.port;
      # Its /ready is on the admin server, which listens on loopback.
      check.tcp.port = store.port;
    };
    # OTLP traces over gRPC.
    tempo = {
      paths = ["/opentelemetry.proto.collector.trace.v1.TraceService/Export"];
      pushPort = store.otlpPort;
      # Its OTLP port answers only gRPC. With replicas, the distributor takes
      # the pushes, and answers /ready only on loopback.
      check =
        if store.replicas.enable
        then {tcp.port = store.otlpPort;}
        else httpReady;
    };
  };
  inherit (ingest.${kind}) paths pushPort check;
  grpc = kind == "tempo";
  multitenancy =
    if kind == "loki"
    then "auth_enabled"
    else "multitenancy_enabled";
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
  # A backend imports the modules of several collectors.
  key = "${toString ./gateway.nix}#${kind}";

  options.idr.${kind}.gateway.collectors = mkOption {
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

  # Another service than the backend's module has none of its options.
  config = lib.optionalAttrs (options ? idr.${kind}.gateway.id) (lib.mkIf (cfg.id != null) {
    idr.${kind}.settings.${multitenancy} = lib.mkDefault true;
    assertions = [
      {
        assertion = store.settings.${multitenancy} == true;
        message = "idr.${kind}.settings.${multitenancy} must be enabled when using the ingest gateway.";
      }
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
      inbound = top.idr-lib.portRules (map tcp (lib.unique [pushPort check.${protocol}.port]));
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
            inbound = top.idr-lib.portRules (map (listener: tcp listener.port) collector.listeners);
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
        inherit grpc;
      };
    };
  });
}
