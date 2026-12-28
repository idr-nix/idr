top: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.niks3;
  url = cfg.settings.server-url or null;
  domains =
    if lib.isString url
    then builtins.match "https?://([^/?#@]+)/?" url
    else null;
  cluster = "niks3-${config.idr.mesh.id}";
  proxyHeader = cfg.settings.mtls-proxy-header or null;
  hidden =
    ["/metrics" "/health" "/healthz" "/readyz"]
    ++ lib.optional (!cfg.ingress.publishStats) "/api/cache-stats";
in {
  _class = "service";
  imports = [top.self.modules.service.envoy-gateways];
  options.idr.niks3.ingress = {
    gateways = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [];
      description = "Names under `idr.envoy.gateways` of the gateways that serve the cache, under the host of `settings.server-url`.";
    };
    publishStats = lib.mkEnableOption "serving the cache's statistics, which need no credential, through the gateways";
  };
  config = lib.mkIf (config.idr.mesh.enable && cfg.ingress.gateways != []) {
    assertions = [
      {
        assertion = domains != null;
        message = "idr.niks3.ingress (${config.systemd.unitName}): set settings.server-url to http(s)://host[:port], the host that the gateways serve.";
      }
      {
        assertion = (cfg.settings.tls-cert or null) == null;
        message = "idr.niks3.ingress (${config.systemd.unitName}): the gateways reach the server over plain HTTP in the mesh. With settings.tls-cert, declare the gateway's routes and upstream TLS yourself.";
      }
    ];
    idr.mesh.peers = lib.listToAttrs (map (name:
      lib.nameValuePair config.idr.envoy.gateways.${name}.id {
        inbound.https = {
          proto = "tcp";
          inherit (cfg) port;
        };
      })
    cfg.ingress.gateways);
    idr.envoy.gateways = lib.genAttrs cfg.ingress.gateways (name: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          inherit (cfg) port;
          peer = config.idr.mesh.id;
        };
        resources.routes = [
          {
            name = config.idr.envoy.gateways.${name}.ingress.routes;
            virtual_hosts = [
              {
                name = cluster;
                domains = lib.optionals (domains != null) domains;
                # niks3 takes this header from any client on its HTTP address
                # unless settings.mtls-proxy-socket is set. It reads the subject
                # header only when this one says SUCCESS.
                request_headers_to_remove = lib.optional (lib.isString proxyHeader && proxyHeader != "") proxyHeader;
                routes =
                  map (path: {
                    match = {inherit path;};
                    direct_response.status = 404;
                  })
                  hidden
                  ++ [
                    {
                      match.prefix = "/";
                      # Read transfers can exceed Envoy's ordinary route timeout.
                      # niks3 applies its own request, streaming and idle timeouts.
                      route = {
                        inherit cluster;
                        timeout = "0s";
                      };
                    }
                  ];
              }
            ];
          }
        ];
      };
    });
  };
}
