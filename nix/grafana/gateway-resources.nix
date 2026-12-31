{lib}: {
  routesByPort,
  # basic_auth's users file of each port that asks for a password.
  usersByPort,
  backendId,
  backendPort,
  websocket,
  # Whether the backend answers gRPC too, over the client's HTTP version.
  grpc,
}: let
  typed = type: {"@type" = "type.googleapis.com/envoy.${type}";};
in {
  routes = lib.attrValues routesByPort;
  listeners =
    lib.mapAttrsToList (port: route: {
      inherit (route) name;
      address.socket_address = {
        address = "::";
        port_value = lib.toInt port;
      };
      filter_chains = [
        {
          filters = [
            {
              name = "envoy.filters.network.http_connection_manager";
              typed_config =
                typed "extensions.filters.network.http_connection_manager.v3.HttpConnectionManager"
                // {
                  stat_prefix = route.name;
                  rds.route_config_name = route.name;
                  normalize_path = true;
                  merge_slashes = true;
                  path_with_escaped_slashes_action = "REJECT_REQUEST";
                  upgrade_configs = lib.optional websocket {upgrade_type = "websocket";};
                  http_filters =
                    lib.optional (usersByPort ? ${port}) {
                      name = "envoy.filters.http.basic_auth";
                      typed_config = typed "extensions.filters.http.basic_auth.v3.BasicAuth" // {users = usersByPort.${port};};
                    }
                    ++ [
                      {
                        name = "envoy.filters.http.router";
                        typed_config = typed "extensions.filters.http.router.v3.Router";
                      }
                    ];
                };
            }
          ];
        }
      ];
    })
    routesByPort;
  clusters = [
    ({
        name = "backend";
        type = "STRICT_DNS";
        dns_lookup_family = "V6_ONLY";
        connect_timeout = "2s";
        load_assignment = {
          cluster_name = "backend";
          endpoints = [
            {
              lb_endpoints = [
                {
                  endpoint.address.socket_address = {
                    address = "${backendId}.mesh";
                    port_value = backendPort;
                  };
                }
              ];
            }
          ];
        };
      }
      // lib.optionalAttrs grpc {
        typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
          typed "extensions.upstreams.http.v3.HttpProtocolOptions"
          // {use_downstream_protocol_config.http2_protocol_options = {};};
      })
  ];
}
