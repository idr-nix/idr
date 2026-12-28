top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  cfg = config.idr.vaultwarden;
  inherit (cfg) ingress origin port settings;
  gateways = lib.unique (ingress.gateways ++ ingress.adminGateways);
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "vaultwarden-${mesh.id}";
  unit = config.systemd.unitName;
  deny = match: {
    inherit match;
    direct_response.status = 404;
  };
  below = path: {path_separated_prefix = "${origin.path}${path}";};
  host = name: {
    name = cluster;
    domains = lib.unique [origin.authority (lib.removeSuffix ":443" origin.authority)];
    request_headers_to_remove = ["forwarded" "x-forwarded-host"];
    request_headers_to_add =
      lib.mapAttrsToList (key: value: {
        header = {inherit key value;};
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }) {
        # The address that Vaultwarden limits and logs by default.
        x-real-ip = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        x-forwarded-for = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        x-forwarded-proto = "https";
      };
    routes =
      # Vaultwarden decodes path segments and skips empty ones, so either would
      # lead past the closed paths. Its clients send neither.
      [(deny {safe_regex.regex = ".*(%|//).*";})]
      ++ lib.optional (!lib.elem name ingress.adminGateways) (deny (below "/admin"))
      # Without mail anybody can register an invited address here, even when
      # sign-ups are off and only the provider may sign people in.
      ++ lib.optional (settings.SSO_ENABLED && settings.SSO_ONLY) (deny (below "/identity/accounts/register"))
      ++ [
        {
          match =
            if origin.path == ""
            then {prefix = "/";}
            else below "";
          route = {
            inherit cluster;
            timeout = "0s";
            upgrade_configs = [{upgrade_type = "websocket";}];
          };
        }
      ]
      ++ lib.optional (origin.path != "") (deny {prefix = "/";});
  };
  names = description:
    mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      example = ["public"];
      inherit description;
    };
in {
  _class = "service";
  key = toString ./ingress.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.vaultwarden.ingress = {
    gateways = names "Envoy gateways that serve the vault at `domain`, by their names in `idr.envoy.gateways`. They refuse the admin page.";
    adminGateways = names "Envoy gateways that serve the vault and also its admin page at `/admin`, which needs `settings.ADMIN_TOKEN`.";
  };

  config = lib.mkIf (gateways != []) {
    assertions = [
      {
        assertion = mesh.enable && origin.scheme == "https";
        message = "The gateways of Vaultwarden ${unit} need an enabled mesh and an HTTPS idr.vaultwarden.domain.";
      }
      {
        assertion = !(settings.DISABLE_ADMIN_TOKEN or false == true) && (ingress.adminGateways == [] || (settings.ADMIN_TOKEN or null) != null);
        message = "Protect the admin page of Vaultwarden ${unit} with settings.ADMIN_TOKEN, not DISABLE_ADMIN_TOKEN, when gateways serve the vault.";
      }
    ];
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.vaultwarden = {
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
