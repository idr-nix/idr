top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  cfg = config.idr.goalert;
  inherit (cfg) origin alertmanagerPort;
  unit = config.systemd.unitName;
  gateways = cfg.ingress.gateways;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "goalert-${mesh.id}";
  oidc = cfg.settings.OIDC or {};
  scopes = oidc.Scopes or "";
  senders = lib.attrValues cfg.alertmanagers;
  webhook = "/api/v2/prometheusalertmanager/incoming";
  public = {
    name = cluster;
    domains = lib.unique [origin.authority (lib.removeSuffix ":443" origin.authority)];
    request_headers_to_remove = ["forwarded" "x-forwarded-host" "x-real-ip"];
    request_headers_to_add =
      lib.mapAttrsToList (key: value: {
        header = {inherit key value;};
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }) {
        x-forwarded-for = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        x-forwarded-proto = "https";
      };
    routes = [
      {
        match.path_separated_prefix = "${origin.path}/health";
        direct_response.status = 404;
      }
      {
        match =
          if origin.path == ""
          then {prefix = "/";}
          else {path_separated_prefix = origin.path;};
        route = {
          inherit cluster;
          timeout = "0s";
        };
      }
    ];
  };
in {
  _class = "service";
  key = toString ./auth.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.goalert = {
    ingress.gateways = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Envoy gateways that serve GoAlert's UI, API and callbacks at the HTTPS publicUrl.";
    };
    oidc.autheliaClient = mkOption {
      type = types.nullOr types.attrs;
      readOnly = true;
      default =
        if oidc.Enable or false
        then {
          client_id = oidc.ClientID;
          redirect_uris = ["${lib.removeSuffix "/" cfg.publicUrl}/api/v2/identity/providers/oidc/callback"];
          scopes = lib.splitString " " (
            if scopes == ""
            then "openid profile email"
            else scopes
          );
          token_endpoint_auth_method = "client_secret_basic";
        }
        else null;
      defaultText = lib.literalMD "The registration derived from publicUrl and settings.OIDC when enabled, otherwise null.";
      description = "Authelia client settings without credentials. Supply the secret digest, claims and authorization policy at the issuer.";
    };
    alertmanagerPort = mkOption {
      type = types.port;
      default = 8082;
      description = "TCP port of the private Prometheus webhook listener, active only with declared Alertmanagers.";
    };
    alertmanagers = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        sender = cfg.alertmanagers.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh ID of the Alertmanager sending notifications.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard key shared with this Alertmanager.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import into an Alertmanager to connect to GoAlert's webhook with a separate integration key.";
          };
        };
        config.module = {config, ...}: {
          _class = "service";
          key = "${toString ./auth.nix}#${mesh.id}#${name}";
          imports = [mesh.peers.${sender.meshId}.module];
          options.idr.goalert-alertmanager.${name}.endpoint = mkOption {
            type = types.str;
            readOnly = true;
            default = "http://${mesh.id}.mesh:${toString alertmanagerPort}${webhook}";
            defaultText = lib.literalMD "The private Prometheus webhook URL on ready GoAlert instances.";
            description = "Webhook URL. Supply the GoAlert integration key as a bearer token in http_config.authorization.credentials_file.";
          };
          config.assertions = [
            {
              assertion = config.idr.mesh.enable && config.idr.mesh.id == sender.meshId;
              message = "Enable the Alertmanager mesh ID declared by idr.goalert.alertmanagers.${name}.";
            }
          ];
        };
      }));
      default = {};
      description = "Alertmanagers allowed to submit Prometheus webhook notifications over the mesh.";
    };
  };

  config = {
    assertions = [
      {
        assertion = gateways == [] || (mesh.enable && origin.scheme == "https");
        message = "GoAlert ingress on ${unit} needs an enabled mesh and an HTTPS publicUrl.";
      }
      {
        assertion = senders == [] || (mesh.enable && lib.all (s: s.meshId != mesh.id) senders);
        message = "GoAlert ${unit} needs an enabled mesh and Alertmanager peers with IDs distinct from its own.";
      }
    ];
    idr.secrets-used = map (s: s.psk) senders;
    idr.mesh = lib.mkIf mesh.enable {
      peers = lib.mkMerge (
        (map (name: {
            ${(gateway name).id}.inbound.goalert = {
              proto = "tcp";
              inherit (cfg) port;
            };
          })
          gateways)
        ++ (map (s: {
            ${s.meshId} = {
              inherit (s) psk;
              inbound.goalert-webhook = {
                proto = "tcp";
                port = alertmanagerPort;
              };
            };
          })
          senders)
      );
      healthChecks.webhook = lib.mkIf (senders != []) {tcp.port = alertmanagerPort;};
    };
    idr.envoy.gateways = lib.mkIf mesh.enable (lib.genAttrs gateways (name: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          peer = mesh.id;
          inherit (cfg) port;
        };
        resources.routes = [
          {
            name = (gateway name).ingress.routes;
            virtual_hosts = [public];
          }
        ];
      };
    }));

    # The browser API also accepts session cookies and query string tokens.
    # Give Alertmanager only the webhook path and forward only bearer credentials.
    systemd.service.wants = lib.optional (senders != []) "${unit}-webhook.service";
    services.webhook = lib.mkIf (senders != []) {
      imports = [top.self.modules.service.nginx];
      idr.network.join = unit;
      idr.nginx.settings.http.server.webhook = {
        listen = "[::]:${toString alertmanagerPort}";
        location."/".return = 404;
        location."= ${webhook}" = {
          client_max_body_size = 0;
          "if" = {
            "($request_method != POST)".return = 405;
            "($args != \"\")".return = 400;
            "($http_authorization !~ \"^Bearer .+\")".return = 401;
          };
          proxy_pass = "http://[::1]:${toString cfg.port}${origin.path}${webhook}";
          proxy_http_version = "1.1";
          proxy_request_buffering = false;
          proxy_pass_request_headers = false;
          proxy_set_header = {
            host = "Host ${origin.authority}";
            proto = "X-Forwarded-Proto ${origin.scheme}";
            authorization = "Authorization $http_authorization";
            mime = "Content-Type application/json";
          };
        };
      };
      systemd.service = {
        after = ["${unit}.service"];
        bindsTo = ["${unit}.service"];
        partOf = ["${unit}.service"];
      };
    };
  };
}
