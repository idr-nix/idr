top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  inherit (config.idr.listmonk) ingress port settings;
  gateway = name: config.idr.envoy.gateways.${name};
  gateways = lib.unique (ingress.gateways ++ ingress.adminGateways ++ ingress.bounceGateways);
  cluster = "listmonk-${mesh.id}";
  url = settings."app.root_url" or null;
  root =
    if lib.isString url
    then lib.removeSuffix "/" url
    else "";
  origin = builtins.match "https://([a-zA-Z0-9.-]+)(:([0-9]{1,5}))?" root;
  publicPort = lib.elemAt origin 2;
  authority = lib.removePrefix "https://" root;
  oidc = settings."security.oidc" or {};
  uploads = lib.removeSuffix "/" (
    if (settings."upload.provider" or "filesystem") == "s3"
    then settings."upload.s3.public_url" or ""
    else settings."upload.filesystem.upload_uri" or "/uploads"
  );
  media = lib.hasPrefix "/" uploads;
  allow = match: {
    inherit match;
    route = {inherit cluster;};
  };
  deny = match: {
    inherit match;
    direct_response.status = 404;
  };
  host = name: let
    public = lib.elem name ingress.gateways;
    admin = lib.elem name ingress.adminGateways;
  in {
    name = cluster;
    domains = lib.unique [authority (lib.removeSuffix ":443" authority)];
    request_headers_to_remove = ["forwarded" "x-forwarded-host" "x-real-ip"];
    request_headers_to_add =
      lib.mapAttrsToList (key: value: {
        header = {inherit key value;};
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }) {
        x-forwarded-for = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        x-forwarded-proto = "https";
      };
    routes =
      lib.optional public (allow {safe_regex.regex = "/((subscription|link|campaign|api/public|archive)/.*|archive([.]xml)?|robots[.]txt)?";})
      ++ lib.optionals admin [
        (deny {path = "/api/health";})
        {
          match.safe_regex.regex = "/((admin|api)(/.*)?|auth/oidc|webhooks/bounce)";
          # The dashboard consumes an unbounded /api/events stream.
          route = {
            inherit cluster;
            timeout = "0s";
          };
        }
      ]
      ++ lib.optionals (admin || public) (
        [(allow {path_separated_prefix = "/public";})]
        ++ lib.optional media (allow {path_separated_prefix = uploads;})
      )
      ++ lib.optional (lib.elem name ingress.bounceGateways) (allow {
        safe_regex.regex = "/webhooks/service/[^/]+";
        headers = [
          {
            name = ":method";
            string_match.exact = "POST";
          }
        ];
      })
      ++ [(deny {prefix = "/";})];
  };
  names = description:
    mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      inherit description;
    };
in {
  _class = "service";
  key = toString ./ingress.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.listmonk = {
    ingress = {
      gateways = names "Envoy gateways for public subscription pages, archives, media and tracking at app.root_url.";
      adminGateways = names "Envoy gateways for listmonk's administration UI, login, authenticated API and bounce endpoint at app.root_url.";
      bounceGateways = names "Envoy gateways for the external providers' bounce webhooks at app.root_url.";
    };
    oidc.autheliaClient = mkOption {
      type = types.nullOr types.attrs;
      readOnly = true;
      default =
        if (oidc.enabled or false) && root != "" && lib.isString (oidc.client_id or null)
        then {
          client_id = oidc.client_id;
          redirect_uris = ["${root}/auth/oidc"];
          scopes = ["openid" "profile" "email"];
          token_endpoint_auth_method = "client_secret_basic";
        }
        else null;
      defaultText = lib.literalMD "Registration derived from `app.root_url` and `security.oidc` when both are configured and OIDC is enabled, otherwise null.";
      description = "Authelia client attributes without credentials. Supply the digest and authorization policy at the issuer.";
    };
  };

  config = lib.mkIf (gateways != []) {
    assertions = [
      {
        assertion = mesh.enable && origin != null && (publicPort == null || (lib.toIntBase10 publicPort > 0 && lib.toIntBase10 publicPort <= 65535));
        message = "listmonk ingress requires an enabled mesh and settings.\"app.root_url\" set to an HTTPS origin.";
      }
      {
        assertion = !media || (builtins.match "/[a-zA-Z0-9_-][a-zA-Z0-9._/-]*" uploads != null && builtins.match "/(admin|auth|api|health|webhooks)(/.*)?" uploads == null);
        message = "Give listmonk media a URL path separate from administration, APIs, health and webhooks.";
      }
    ];
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.listmonk = {
          proto = "tcp";
          inherit port;
        };
      })
      gateways));
    idr.envoy.gateways = lib.mkIf mesh.enable (lib.genAttrs gateways (name: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          peer = mesh.id;
          inherit port;
        };
        resources.routes = [
          {
            name = (gateway name).ingress.routes;
            virtual_hosts = [(host name)];
          }
        ];
      };
    }));
  };
}
