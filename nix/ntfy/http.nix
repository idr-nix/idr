top: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh;
  inherit (config.idr.ntfy) ingress port settings;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "ntfy-${mesh.id}";
  forwarded = settings.proxy-forwarded-header or null;
  url = settings.base-url or null;
  base =
    if builtins.isString url
    then lib.removeSuffix "/" url
    else "";
  parts = builtins.match "https://([a-zA-Z0-9.-]+)(:([0-9]{1,5}))?" base;
  publicPort = lib.elemAt parts 2;
  host = {
    name = cluster;
    domains =
      if parts == null
      then []
      else [(lib.removePrefix "https://" base)] ++ lib.optional (publicPort == "443") (lib.head parts);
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
        match.safe_regex.regex = "/v1/(account(/.*)?|config|webpush)";
        route = {inherit cluster;};
      }
      {
        match.safe_regex.regex = "/(metrics|v1)(/.*)?";
        direct_response.status = 404;
      }
      {
        # Subscription paths can have a comma-separated list of topics.
        match.safe_regex.regex = "/[^/]+/(json|sse|raw|ws|auth)";
        route = {
          inherit cluster;
          timeout = "0s";
          upgrade_configs = [{upgrade_type = "websocket";}];
        };
      }
      {
        # Leave encoded first segments out: ntfy routes the decoded path.
        match.safe_regex.regex = "/([-_a-zA-Z0-9.:]+(/.*)?)?";
        route = {
          inherit cluster;
          timeout = "0s";
        };
      }
      {
        match.prefix = "/";
        direct_response.status = 404;
      }
    ];
  };
in {
  _class = "service";
  key = toString ./http.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.ntfy.ingress.gateways = lib.mkOption {
    type = lib.types.listOf lib.types.nonEmptyStr;
    default = [];
    description = "Envoy gateways that serve ntfy's web app and client API at the HTTPS base-url.";
  };

  config = lib.mkIf (ingress.gateways != []) {
    assertions = [
      {
        assertion =
          mesh.enable
          && parts != null
          && (publicPort == null || (lib.toIntBase10 publicPort > 0 && lib.toIntBase10 publicPort <= 65535));
        message = "ntfy ingress needs an enabled mesh and an HTTPS settings.base-url with a host and optional port.";
      }
      {
        assertion = lib.elem (settings.behind-proxy or null) [null false] || forwarded == null || (lib.isString forwarded && lib.toLower forwarded == "x-forwarded-for");
        message = "Use the default proxy-forwarded-header with ntfy ingress. Envoy sets X-Forwarded-For to the client's address.";
      }
    ];
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.ntfy-http = {
          proto = "tcp";
          inherit port;
        };
      })
      ingress.gateways));
    idr.envoy.gateways = lib.mkIf mesh.enable (lib.genAttrs ingress.gateways (name: {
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
