top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mailpit;
  oidc = cfg.oidc;
  mesh = config.idr.mesh;
  name = "${mesh.id}-mailpit";
  ingress = config.idr.envoy.gateways.${oidc.gateway};
  http = {
    proto = "tcp";
    port = cfg.httpPort;
  };
  inherit (import ../preset/network/ports.nix {inherit lib;}) overlap;
  exposesHttp = link:
    lib.any (overlap http) link.inbound
    || lib.any (entry: overlap http (entry // lib.optionalAttrs (entry.targetPort != null) {port = entry.targetPort;})) link.publish;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  issuerHost = lib.head (lib.splitString ":" (lib.head (lib.splitString "/" (lib.removePrefix "https://" oidc.issuer))));
  # Authelia determines its issuer from the HTTPS request at the ingress.
  # Use that same listener for the back channel, without public DNS.
  issuerCluster = {
    name = "${name}-issuer";
    type = "STATIC";
    load_assignment = {
      cluster_name = "${name}-issuer";
      endpoints = [
        {
          lb_endpoints = [
            {
              endpoint.address.socket_address = {
                address = "::1";
                port_value = oidc.issuerPort;
              };
            }
          ];
        }
      ];
    };
    transport_socket = {
      name = "envoy.transport_sockets.tls";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext";
        sni = issuerHost;
        auto_sni_san_validation = true;
        common_tls_context.validation_context.trusted_ca.filename = toString oidc.caBundle;
      };
    };
  };
  endpoint = uri: {
    inherit uri;
    cluster =
      if oidc.issuerCluster == null
      then issuerCluster.name
      else oidc.issuerCluster;
    timeout = "5s";
  };
  filter = extension: type: settings: {
    name = "envoy.filters.http.${extension}";
    typed_config = {"@type" = "type.googleapis.com/envoy.extensions.filters.http.${extension}.v3.${type}";} // settings;
  };
  policy = groups: methods: {
    principals = map (group: {
      sourced_metadata.metadata_matcher = {
        filter = "envoy.filters.http.jwt_authn";
        path = [{key = "identity";} {key = "groups";}];
        value.list_match.one_of.string_match.exact = group;
      };
    }) (lib.unique groups);
    permissions =
      map (method: {
        header = {
          name = ":method";
          string_match.exact = method;
        };
      })
      methods;
  };
  # A browser can reuse a wildcard certificate's HTTP/2 connection for
  # another host. Ask it to retry with the right SNI before starting OAuth.
  misdirected = domain: disabled: {
    name = "${name}-misdirected";
    domains = [domain];
    typed_per_filter_config = lib.genAttrs (map (filter: "envoy.filters.http.${filter}") disabled) (_: {
      "@type" = "type.googleapis.com/envoy.config.route.v3.FilterConfig";
      is_optional = true;
      disabled = true;
    });
    routes = [
      {
        match.prefix = "/";
        direct_response.status = 421;
      }
    ];
  };
  readers = oidc.readGroups ++ oidc.writeGroups;
  filters = [
    (filter "oauth2" "OAuth2" {
      config = {
        token_endpoint = endpoint oidc.tokenEndpoint;
        authorization_endpoint = oidc.authorizationEndpoint;
        auth_type = "BASIC_AUTH";
        auth_scopes = ["openid" "groups"];
        credentials = {
          client_id = oidc.clientId;
          token_secret.name = "${name}-client";
          hmac_secret.name = "${name}-cookie";
        };
        redirect_uri = "https://${oidc.host}/oauth/callback";
        allowed_redirect_domains = [oidc.host];
        redirect_path_matcher.path.exact = "/oauth/callback";
        signout_path.path.exact = "/oauth/logout";
        forward_id_token.header = "authorization";
      };
    })
    (filter "jwt_authn" "JwtAuthentication" {
      providers.inbox = {
        inherit (oidc) issuer;
        audiences = [oidc.clientId];
        require_expiration = true;
        remote_jwks.http_uri = endpoint oidc.jwksUri;
        from_headers = [
          {
            name = "authorization";
            value_prefix = "Bearer ";
          }
        ];
        payload_in_metadata = "identity";
      };
      rules = [
        {
          match.prefix = "/";
          requires.provider_name = "inbox";
        }
      ];
    })
    (filter "rbac" "RBAC" {
      rules = {
        action = "ALLOW";
        policies =
          lib.optionalAttrs (readers != []) {read = policy readers ["GET" "HEAD"];}
          // lib.optionalAttrs (oidc.writeGroups != []) {write = policy oidc.writeGroups ["PUT" "DELETE"];};
      };
    })
    (filter "router" "Router" {})
  ];
  text = description:
    mkOption {
      type = types.nonEmptyStr;
      inherit description;
    };
  groups = description:
    mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      inherit description;
    };
in {
  options.idr.mailpit.oidc = mkOption {
    default = null;
    description = "Publish the inbox through an Envoy HTTPS ingress with group authorization.";
    type = types.nullOr (types.submodule ({config, ...}: {
      options = {
        gateway = mkOption {
          type = types.nonEmptyStr;
          default = "public";
          description = "Entry in idr.envoy.gateways serving the inbox.";
        };
        host = mkOption {
          type = types.strMatching "[a-zA-Z0-9.-]+";
          description = "Dedicated HTTPS host of the inbox.";
        };
        issuer = mkOption {
          type = types.strMatching "https://[^/]+(/.*)?";
          description = "Exact HTTPS issuer URL.";
        };
        issuerCluster = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Existing Envoy cluster for token and JWKS requests. By default the issuer shares this ingress.";
        };
        issuerPort = mkOption {
          type = types.port;
          default = 443;
          description = "HTTPS listener port on loopback when the issuer shares this ingress.";
        };
        caBundle = mkOption {
          type = types.path;
          default = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          defaultText = lib.literalMD "The nixpkgs CA bundle";
          description = "Trusted CAs of the issuer's HTTPS listener on this ingress.";
        };
        authorizationEndpoint = text "Public authorization endpoint.";
        tokenEndpoint = text "Token endpoint on the issuer cluster.";
        jwksUri = text "Signing key set on the issuer cluster.";
        clientId = text "Confidential client ID and required ID token audience.";
        clientSecret = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Client secret source for the ingress.";
        };
        cookieSecret = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Random session key source shared by the ingress replicas.";
        };
        readGroups = groups "Groups allowed to browse and download mail.";
        writeGroups = groups "Groups also allowed to delete mail and manage tags and read status.";
      };
      config = {
        authorizationEndpoint = lib.mkDefault "${config.issuer}/api/oidc/authorization";
        tokenEndpoint = lib.mkDefault "${config.issuer}/api/oidc/token";
        jwksUri = lib.mkDefault "${config.issuer}/jwks.json";
      };
    }));
  };

  config = lib.mkIf (oidc != null) {
    assertions = [
      {
        assertion =
          !lib.any exposesHttp (lib.attrValues config.idr.network.links)
          && lib.all (id: id == ingress.id || !lib.any (overlap http) mesh.peers.${id}.inbound) (lib.attrNames mesh.peers);
        message = "Only the OIDC ingress may reach Mailpit HTTP.";
      }
    ];
    idr.mesh.peers.${ingress.id}.inbound = [http];
    idr.envoy.gateways.${oidc.gateway}.ingress = {
      secrets = {
        "${name}-client" = oidc.clientSecret;
        "${name}-cookie" = oidc.cookieSecret;
      };
      # A private route table keeps requests with a different Host on this
      # TLS connection from bypassing the other hosts' authorization filters.
      chain = {
        serverNames = [oidc.host];
        connectionManager = {
          rds.route_config_name = name;
          http_filters = filters;
          upgrade_configs = [{upgrade_type = "websocket";}];
        };
      };
      envoy = {
        meshClusters.${name} = {
          peer = mesh.id;
          port = cfg.httpPort;
        };
        resources.clusters = lib.optional (oidc.issuerCluster == null) issuerCluster;
        resources.routes = [
          {
            name = ingress.ingress.routes;
            virtual_hosts = [(misdirected oidc.host ["ext_authz"])];
          }
          {
            inherit name;
            virtual_hosts = [
              {
                inherit name;
                domains = [oidc.host];
                request_headers_to_remove = ["cookie" "authorization"];
                routes = [
                  {
                    match.prefix = "/";
                    route = {
                      cluster = name;
                      timeout = "0s";
                    };
                  }
                ];
              }
              (misdirected "*" ["oauth2" "jwt_authn" "rbac"])
            ];
          }
        ];
      };
    };
  };
}
