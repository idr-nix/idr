top: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.forgejo;
  inherit (cfg.settings) server security;
  inherit (config.idr.mesh) id ipv6Prefix;
  parsed = builtins.match "https://([a-zA-Z0-9.-]+)(:([0-9]{1,5}))?(/[^?#]*)?" (server.ROOT_URL or "");
  domain = lib.head parsed;
  port = lib.elemAt parsed 2;
  authority = domain + lib.optionalString (port != null) ":${port}";
  identityHeaders = [
    (security.REVERSE_PROXY_AUTHENTICATION_USER or "X-WEBAUTH-USER")
    (security.REVERSE_PROXY_AUTHENTICATION_EMAIL or "X-WEBAUTH-EMAIL")
    (security.REVERSE_PROXY_AUTHENTICATION_FULL_NAME or "X-WEBAUTH-FULLNAME")
  ];
  prefix =
    if parsed == null || lib.last parsed == null
    then ""
    else lib.removeSuffix "/" (lib.last parsed);
  gateways = lib.unique (cfg.ingress.gateways ++ cfg.ssh.gateways);
  gateway = n: config.idr.envoy.gateways.${n};
  cluster = "forgejo-${id}";
  ssh = "${cluster}-ssh";
  http = n: lib.elem n cfg.ingress.gateways;
  tcp = n: lib.elem n cfg.ssh.gateways;
  backend = port: {
    peer = id;
    inherit port;
  };
  routes = n: [
    {
      name = (gateway n).ingress.routes;
      virtual_hosts = [
        {
          name = cluster;
          domains = [authority] ++ lib.optional (port != null && lib.toIntBase10 port == 443) domain;
          request_headers_to_remove = ["forwarded" "x-forwarded-host" "x-real-ip"] ++ map lib.toLower identityHeaders;
          request_headers_to_add =
            lib.mapAttrsToList (key: value: {
              header = {inherit key value;};
              append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
            }) {
              x-forwarded-for = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
              x-forwarded-proto = "https";
            };
          routes =
            map (path: {
              match.path_separated_prefix = "${prefix}${path}";
              direct_response.status = 404;
            }) ["/metrics" "/api/healthz"]
            ++ [
              {
                match.prefix = "${prefix}/";
                route =
                  {
                    inherit cluster;
                    timeout = "0s";
                  }
                  // lib.optionalAttrs (prefix != "") {prefix_rewrite = "/";};
              }
            ];
        }
      ];
    }
  ];
  listener = {
    name = ssh;
    address.socket_address = {
      address = "::";
      ipv4_compat = true;
      port_value = server.SSH_PORT;
    };
    filter_chains = [
      {
        filters = [
          {
            name = "envoy.filters.network.tcp_proxy";
            typed_config = {
              "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
              stat_prefix = ssh;
              cluster = ssh;
              idle_timeout = "0s";
            };
          }
        ];
      }
    ];
  };
in {
  config = lib.mkIf config.idr.mesh.enable {
    assertions = [
      {
        assertion = cfg.ingress.gateways == [] || (parsed != null && (port == null || (lib.toIntBase10 port > 0 && lib.toIntBase10 port <= 65535)));
        message = "Forgejo ingress requires an HTTPS server.ROOT_URL.";
      }
    ];
    idr.forgejo.settings.security.REVERSE_PROXY_TRUSTED_PROXIES = lib.mkIf (cfg.ingress.gateways != []) (lib.concatMapStringsSep "," (n:
      top.idr-lib.meshRange {
        inherit ipv6Prefix;
        inherit (gateway n) id;
      })
    cfg.ingress.gateways);
    idr.mesh.peers = lib.mkMerge (map (n: {
        ${(gateway n).id}.inbound = {
          http = lib.mkIf (http n) {
            proto = "tcp";
            port = server.HTTP_PORT;
          };
          ssh = lib.mkIf (tcp n) {
            proto = "tcp";
            port = server.SSH_LISTEN_PORT;
          };
        };
      })
      gateways);
    idr.envoy.gateways = lib.genAttrs gateways (n: {
      ingress.envoy = {
        meshClusters = lib.optionalAttrs (http n) {${cluster} = backend server.HTTP_PORT;} // lib.optionalAttrs (tcp n) {${ssh} = backend server.SSH_LISTEN_PORT;};
        resources = {
          routes = lib.mkIf (http n) (routes n);
          listeners = lib.mkIf (tcp n) [listener];
        };
      };
    });
  };
}
