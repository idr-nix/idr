top: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh;
  inherit (config.idr.dex) port settings;
  inherit (config.idr.dex.ingress) gateways;
  unit = config.systemd.unitName;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "dex-${mesh.id}";
  origin = builtins.match "https://([^/]+)(/.*)?" settings.issuer;
  authority = lib.head origin;
  path = lib.removeSuffix "/" (toString (lib.last origin));
  host = {
    name = cluster;
    domains = lib.unique [authority (lib.removeSuffix ":443" authority)];
    request_headers_to_add = [
      {
        header = {
          key = "x-forwarded-for";
          value = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        };
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }
    ];
    routes = [
      {
        match.path_separated_prefix = "${path}/healthz";
        direct_response.status = 404;
      }
      {
        match =
          if path == ""
          then {prefix = "/";}
          else {path_separated_prefix = path;};
        route = {inherit cluster;};
      }
    ];
  };
in {
  _class = "service";
  key = toString ./ingress.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.dex.ingress.gateways = lib.mkOption {
    type = lib.types.listOf lib.types.nonEmptyStr;
    default = [];
    description = "Envoy gateways that serve Dex at its HTTPS issuer URL.";
  };

  config = lib.mkIf (gateways != []) {
    assertions = [
      {
        assertion = mesh.enable && origin != null;
        message = "The ingress of Dex ${unit} needs an enabled mesh and an HTTPS issuer.";
      }
      {
        assertion = lib.all (connector: connector.type or null != "authproxy") (settings.connectors or []);
        message = "The authproxy connector of Dex ${unit} believes the identity headers of every request, which clients of idr.dex.ingress.gateways can send. Route it from the proxy that authenticates them.";
      }
    ];
    idr.dex.settings.web.clientRemoteIP = lib.mkIf mesh.enable (lib.mkDefault {
      header = "X-Forwarded-For";
      trustedProxies = map (name:
        top.idr-lib.meshRange {
          inherit (mesh) ipv6Prefix;
          inherit (gateway name) id;
        })
      gateways;
    });
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.dex = {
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
            virtual_hosts = [host];
          }
        ];
      };
    }));
  };
}
