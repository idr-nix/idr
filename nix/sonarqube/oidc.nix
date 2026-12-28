{
  top,
  host,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.sonarqube.ingress;
  inherit (cfg) oidc;
  inherit (host) name;
  scopes = ["openid" "profile" "email"] ++ lib.optional (oidc.groups != null) "groups";
  redirect = "https://${cfg.domain}/oauth/callback";
  issuerHost = lib.head (lib.splitString ":" (lib.head (lib.splitString "/" (lib.removePrefix "https://" oidc.issuer))));
  localIssuer = {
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
      then localIssuer.name
      else oidc.issuerCluster;
    timeout = "5s";
  };
  filter = extension: type: settings: {
    name = "envoy.filters.http.${extension}";
    typed_config = {"@type" = "type.googleapis.com/envoy.extensions.filters.http.${extension}.v3.${type}";} // settings;
  };

  # SonarQube needs its own session for CSRF checks. Keep its cookies and
  # translate only verified claims. A lone comma tells SonarQube to clear the
  # old groups, whereas an absent header leaves group membership untouched.
  identity = ''
    ${lib.optionalString (oidc.groups != null) ''
      local groups = { ${lib.concatMapStringsSep ", " (group: "[${builtins.toJSON group}]=true") oidc.groups} }
    ''}
    function envoy_on_request(handle)
      local h = handle:headers()
      for _, key in ipairs({"login", "name", "email", "groups"}) do
        h:remove("x-forwarded-" .. key)
      end
      local token = handle:streamInfo():dynamicMetadata():get("envoy.filters.http.jwt_authn").identity
      local login = token[${builtins.toJSON oidc.loginClaim}]
      if type(login) ~= "string" or login == "" or login:find("%c") then
        return handle:respond({[":status"]="403"}, "Missing login claim")
      end
      h:add("x-forwarded-login", login)
      for _, key in ipairs({"name", "email"}) do
        if type(token[key]) == "string" and not token[key]:find("%c") then
          h:add("x-forwarded-" .. key, token[key])
        end
      end
      ${lib.optionalString (oidc.groups != null) ''
      local selected = {}
      if type(token.groups) == "table" then
        for _, group in ipairs(token.groups) do
          if groups[group] then table.insert(selected, group) end
        end
      end
      h:add("x-forwarded-groups", #selected == 0 and "," or table.concat(selected, ","))
    ''}
      local session = {}
      for key, value in (h:get("cookie") or ""):gmatch("([%w_%-]+)=([^;]*)") do
        if key == "JWT-SESSION" or key == "XSRF-TOKEN" then
          table.insert(session, key .. "=" .. value)
        end
      end
      h:remove("cookie")
      if #session > 0 then h:add("cookie", table.concat(session, "; ")) end
    end
  '';
  filters = [
    (filter "oauth2" "OAuth2" {
      config = {
        token_endpoint = endpoint oidc.tokenEndpoint;
        authorization_endpoint = oidc.authorizationEndpoint;
        auth_type = "BASIC_AUTH";
        auth_scopes = scopes;
        credentials = {
          client_id = oidc.clientId;
          token_secret.name = "${name}-client";
          hmac_secret.name = "${name}-cookie";
        };
        redirect_uri = redirect;
        allowed_redirect_domains = [cfg.domain];
        redirect_path_matcher.path.exact = "/oauth/callback";
        signout_path.path.exact = "/oauth/logout";
        forward_id_token.header = "authorization";
      };
    })
    (filter "jwt_authn" "JwtAuthentication" {
      providers.sonar = {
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
          requires.provider_name = "sonar";
        }
      ];
    })
    (filter "lua" "Lua" {default_source_code.inline_string = identity;})
    (filter "router" "Router" {})
  ];
  # A browser can reuse a TLS connection for a different authority.
  misdirected = domain: disabled: {
    name = "${name}-misdirected";
    domains = [domain];
    typed_per_filter_config = lib.genAttrs (map (f: "envoy.filters.http.${f}") disabled) (_: {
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
  text = description:
    mkOption {
      type = types.nonEmptyStr;
      inherit description;
    };
in {
  _class = "service";
  key = toString ./oidc.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "The SonarQube OIDC client needs an overlapping registration before changing its secret."
      (lib.optional (oidc != null) oidc.clientSecret))
    (top.idr-lib.blockSecretRotation "The SonarQube ingress replicas must share the key that authenticates their session cookies."
      (lib.optional (oidc != null) oidc.cookieSecret))
  ];
  options.idr.sonarqube.ingress = {
    oidc = mkOption {
      default = null;
      description = "Authenticate the UI through Envoy's OIDC filters and SonarQube's trusted HTTP headers.";
      type = types.nullOr (types.submodule ({config, ...}: {
        options = {
          issuer = mkOption {
            type = types.strMatching "https://[^/]+(/.*)?";
            description = "Exact issuer in the ID token.";
          };
          issuerCluster = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Existing Envoy cluster for token and JWKS requests. By default use the HTTPS listener of this ingress.";
          };
          issuerPort = mkOption {
            type = types.port;
            default = 443;
            description = "Ingress listener port for issuer requests on loopback.";
          };
          caBundle = mkOption {
            type = types.path;
            default = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            defaultText = lib.literalMD "The nixpkgs CA bundle";
            description = "Trust roots for the shared ingress's issuer certificate.";
          };
          authorizationEndpoint = text "Public authorization endpoint.";
          tokenEndpoint = text "Token endpoint on the issuer cluster.";
          jwksUri = text "Issuer's JSON Web Key Set endpoint.";
          clientId = text "Confidential client ID and required ID token audience.";
          clientSecret = mkOption {
            type = top.idr-lib.types.secretSource;
            description = "OIDC client secret source for the ingress.";
          };
          cookieSecret = mkOption {
            type = top.idr-lib.types.secretSource;
            description = "Random cookie secret source shared by the ingress replicas.";
          };
          loginClaim = mkOption {
            type = types.strMatching "[a-zA-Z0-9:._-]+";
            default = "preferred_username";
            description = "Stable ID token string claim used as SonarQube login.";
          };
          groups = mkOption {
            type = types.nullOr (types.listOf (types.strMatching "[^,[:cntrl:]]+"));
            default = null;
            description = "SonarQube group names to synchronize from the groups claim. Null keeps local memberships. An empty list clears synchronized memberships.";
          };
        };
        config = {
          authorizationEndpoint = lib.mkDefault "${config.issuer}/api/oidc/authorization";
          tokenEndpoint = lib.mkDefault "${config.issuer}/api/oidc/token";
          jwksUri = lib.mkDefault "${config.issuer}/jwks.json";
        };
      }));
    };
    autheliaClient = mkOption {
      type = types.nullOr types.attrs;
      readOnly = true;
      default =
        if oidc == null
        then null
        else {
          client_id = oidc.clientId;
          redirect_uris = [redirect];
          inherit scopes;
          token_endpoint_auth_method = "client_secret_basic";
          require_pkce = true;
          pkce_challenge_method = "S256";
        };
      defaultText = lib.literalMD "OIDC registration for this UI, or null.";
      description = "Issuer registration to combine with a secret digest, claims and policy in Authelia.";
    };
  };

  config = lib.mkIf (oidc != null) {
    idr.sonarqube.settings."sonar.web.sso.enable" = true;
    idr.envoy.gateways = lib.genAttrs cfg.gateways (gateway: {
      ingress = {
        secrets = {
          "${name}-client" = oidc.clientSecret;
          "${name}-cookie" = oidc.cookieSecret;
        };
        chain = {
          serverNames = [cfg.domain];
          connectionManager = {
            rds.route_config_name = name;
            http_filters = filters;
          };
        };
        envoy.resources = {
          clusters = lib.optional (oidc.issuerCluster == null) localIssuer;
          routes = [
            {
              name = config.idr.envoy.gateways.${gateway}.ingress.routes;
              virtual_hosts = [(misdirected cfg.domain ["ext_authz"])];
            }
            {
              inherit name;
              virtual_hosts = [
                (host // {request_headers_to_remove = ["authorization"];})
                (misdirected "*" ["oauth2" "jwt_authn" "lua"])
              ];
            }
          ];
        };
      };
    });
  };
}
