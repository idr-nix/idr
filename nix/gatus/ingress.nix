top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  inherit (config.idr.gatus) ingress;
  inherit (config.idr.gatus.settings) web;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "gatus-${mesh.id}";
  host = {
    name = cluster;
    domains = [ingress.domain];
    # Gatus serves badges and history before its own security middleware.
    typed_per_filter_config = lib.optionalAttrs (ingress.access == "ext_authz") {
      "envoy.filters.http.ext_authz" = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
        check_settings = {};
      };
    };
    routes = [
      {
        match = {
          safe_regex.regex = "/((api/v1|css|img|js|endpoints|suites|oidc|authorization-code)/.*|[a-zA-Z0-9_-]+[.][a-zA-Z0-9]+)?";
          headers = [
            {
              name = ":method";
              string_match.safe_regex.regex = "GET|HEAD";
            }
          ];
        };
        route = {inherit cluster;};
      }
      {
        match.prefix = "/";
        direct_response.status = 404;
      }
    ];
  };
in {
  _class = "service";
  key = toString ./ingress.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.gatus.ingress = {
    gateways = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Envoy gateways that serve the read-only Gatus dashboard over HTTPS.";
    };
    domain = mkOption {
      type = types.nullOr (types.strMatching "[a-zA-Z0-9.-]+(:[0-9]+)?");
      default = null;
      description = "Dashboard domain, including a nonstandard port.";
    };
    access = mkOption {
      type = types.enum ["ext_authz" "public"];
      default = "ext_authz";
      description = "Require the ingress's external authorization filter on every dashboard route, or publish the page and its history.";
    };
  };

  config = lib.mkIf (ingress.gateways != []) {
    assertions = [
      {
        assertion = mesh.enable && ingress.domain != null && web.address == "[::]" && (web.tls or null) == null;
        message = "Set idr.gatus.ingress.domain and use an enabled mesh with Gatus serving HTTP on [::] behind Envoy.";
      }
    ];
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.gatus = {
          proto = "tcp";
          inherit (web) port;
        };
      })
      ingress.gateways));
    idr.envoy.gateways = lib.mkIf mesh.enable (lib.genAttrs ingress.gateways (name: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          peer = mesh.id;
          inherit (web) port;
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
