# The store behind Envoy ingresses that `idr.envoy.gateways` names: each
# serves it under `domains`, terminates the clients' TLS, and reaches the
# daemon over HTTP/2 without TLS in the mesh.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.nix-grpc-store;
  port = lib.toInt (lib.last (builtins.match ".*:([0-9]+)" cfg.listen));
  cluster = "nix-grpc-store-${config.idr.mesh.id}";
in {
  _class = "service";
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.nix-grpc-store.ingress = {
    gateways = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      example = ["public"];
      description = ''
        Names under `idr.envoy.gateways` of the gateways that serve the
        store under `domains`. Only they and the declared peers reach
        nix-grpc-daemon's port, without TLS: omit nix-grpc-daemon's
        certificate. A gateway forwards a caller's token, not its
        certificate: identify callers by `oidc`.
      '';
    };
    domains = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      example = ["builder.example.com"];
      description = ''
        Host names under which the gateways serve the store, at whatever
        port. A client's address is one of them, with the gateway's port
        unless that is 443.
      '';
    };
  };

  config = lib.mkIf (config.idr.mesh.enable && cfg.ingress.gateways != []) {
    idr.mesh.peers = lib.listToAttrs (map (name:
      lib.nameValuePair config.idr.envoy.gateways.${name}.id {
        inbound.grpc = {
          proto = "tcp";
          inherit port;
        };
      })
    cfg.ingress.gateways);
    idr.envoy.gateways = lib.genAttrs cfg.ingress.gateways (name: {
      # Uploads keep their speed, without changing the listener for others.
      ingress.chain = {
        serverNames = cfg.ingress.domains;
        connectionManager.http2_protocol_options = import ./windows.nix;
      };
      ingress.envoy = {
        meshClusters.${cluster} = {
          inherit port;
          peer = config.idr.mesh.id;
        };
        resources = {
          clusters = [
            {
              name = cluster;
              connect_timeout = "5s";
              # Streams last hours; Envoy's defaults would refuse the next ones.
              circuit_breakers.thresholds = [
                {
                  max_connections = 1000000;
                  max_pending_requests = 1000000;
                  max_requests = 1000000;
                }
              ];
              typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" = {
                "@type" = "type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions";
                explicit_http_config.http2_protocol_options.connection_keepalive = {
                  interval = "30s";
                  timeout = "10s";
                };
              };
            }
          ];
          routes = [
            {
              name = config.idr.envoy.gateways.${name}.ingress.routes;
              virtual_hosts = [
                {
                  name = cluster;
                  # With any port too: a client names the port of its
                  # address, unless that is 443.
                  domains = lib.concatMap (domain: [domain "${domain}:*"]) cfg.ingress.domains;
                  routes = [
                    {
                      match = {
                        prefix = "/";
                        grpc = {};
                      };
                      # Builds stream for hours without a word: neither
                      # Envoy's time for a response nor the listener's for
                      # an idle stream applies.
                      route = {
                        inherit cluster;
                        timeout = "0s";
                        idle_timeout = "0s";
                      };
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    });
  };
}
