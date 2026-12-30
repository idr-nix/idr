{
  top,
  public,
  prefix,
  settings,
  signed,
  network,
  host,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  inherit (config.idr.imgproxy) ingress port;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "imgproxy-${mesh.id}";
  raw = lib.toList (settings.IMGPROXY_ALLOWED_SOURCES or []);
  sources = lib.concatMap (s: map lib.trim (lib.splitString "," s)) (lib.filter lib.isString raw);
  valid = s: lib.hasPrefix "local://" s || builtins.match "[a-zA-Z][a-zA-Z0-9+.-]*://[^/@?#[:space:]]+/.*" s != null;
  vhost = {
    name = cluster;
    domains = [ingress.domain];
    request_headers_to_remove = ["cf-connecting-ip" "x-real-ip" "x-forwarded-host" "forwarded"];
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
        match = {
          safe_regex.regex = "${lib.escapeRegex prefix}/[a-zA-Z0-9_-]+/.+";
          headers = [
            {
              name = ":method";
              string_match.safe_regex.regex = "GET|OPTIONS";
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

  options.idr.imgproxy.ingress = {
    gateways = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Envoy gateways serving signed image URLs over HTTPS.";
    };
    domain = mkOption {
      type = types.nullOr (types.strMatching "[a-zA-Z0-9.-]+(:[0-9]+)?");
      default = null;
      description = "Public image hostname, including a nonstandard port.";
    };
  };

  config = lib.mkIf public {
    assertions = [
      {
        assertion = mesh.enable && ingress.domain != null && lib.elem host ["" "[::]"] && network != "tcp4";
        message = "Set idr.imgproxy.ingress.domain and use a mesh listener on all IPv6 addresses.";
      }
      {
        assertion = signed && lib.elem (settings.IMGPROXY_TRUSTED_SIGNATURES or []) ["" []];
        message = "The imgproxy ingress requires signing keys and no trusted signature bypass.";
      }
      {
        # imgproxy checks only the original URL against the list of prefixes.
        assertion = lib.all lib.isString raw && sources != [] && lib.all valid sources && lib.elem (settings.IMGPROXY_MAX_REDIRECTS or null) [0 "0"];
        message = "For the imgproxy ingress, set IMGPROXY_ALLOWED_SOURCES to source prefixes with a slash after each host or bucket, and leave redirects disabled.";
      }
    ];
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.imgproxy = {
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
            virtual_hosts = [vhost];
          }
        ];
      };
    }));
  };
}
