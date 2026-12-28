top: {
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh;
  inherit (config.idr.jellyfin) ingress port;
  inherit (config.idr.jellyfin.settings) network;
  meshed = mesh.enable && mesh.ipv6Prefix != null;
  gateway = name: config.idr.envoy.gateways.${name};
  cluster = "jellyfin-${mesh.id}";

  # Jellyfin ignores every other entry when there is one for "all".
  entries = map (lib.splitString "=") (network.PublishedServerUriBySubnet or []);
  entriesFor = subnet: lib.filter (entry: lib.length entry == 2 && lib.toLower (lib.head entry) == subnet) entries;
  published =
    if entriesFor "all" != []
    then entriesFor "all"
    else entriesFor "external";
  parsed =
    if lib.length published == 1
    then builtins.match "https://([a-zA-Z0-9.-]+)(:([1-9][0-9]{0,4}))?((/[a-zA-Z0-9._~-]+)*)/?" (lib.trim (lib.last (lib.head published)))
    else null;
  domain = lib.head parsed;
  publicPort = lib.elemAt parsed 2;

  base = config.idr.jellyfin.runtime.basePath;
  basePattern = lib.escapeRegex base;

  host = {
    name = cluster;
    domains =
      if parsed == null
      then []
      else
        [(domain + lib.optionalString (publicPort != null) ":${publicPort}")]
        ++ lib.optional (publicPort == "443") domain;
    request_headers_to_remove = [
      "forwarded"
      "x-forwarded-host"
      "x-forwarded-port"
      "x-forwarded-prefix"
      "x-original-for"
      "x-original-host"
      "x-original-proto"
      "x-real-ip"
    ];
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
        # Jellyfin matches paths case-insensitively.
        match.safe_regex.regex = "${basePattern}/(?i:metrics|health|startup)(/.*)?";
        direct_response.status = 404;
      }
      {
        # Leave encoded first segments out: Jellyfin routes the decoded path.
        match.safe_regex.regex = "${basePattern}(/([-_a-zA-Z0-9.~]+(/.*)?)?)?";
        route = {
          inherit cluster;
          timeout = "0s";
          upgrade_configs = [{upgrade_type = "websocket";}];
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
  key = toString ./ingress.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.jellyfin.ingress.gateways = lib.mkOption {
    type = lib.types.listOf lib.types.nonEmptyStr;
    default = [];
    example = ["public"];
    description = ''
      Envoy gateways that serve Jellyfin's web app and API, by their names in
      `idr.envoy.gateways`. Jellyfin trusts their forwarded headers.

      The public address comes from
      `idr.jellyfin.settings.network.PublishedServerUriBySubnet`, which needs
      exactly one `all=` entry or, without one, exactly one `external=` entry.
      Its value has the form `https://<host>[:<port>][<BaseUrl>][/]`, such as
      `all=https://media.example.com`. The port defaults to 443, and the path
      must equal `settings.network.BaseUrl`, whose segments can contain
      letters, digits and `.`, `_`, `~` and `-`.
    '';
  };

  config = lib.mkIf (ingress.gateways != []) {
    assertions = [
      {
        assertion = meshed;
        message = "idr.jellyfin.ingress.gateways needs an enabled mesh with idr.mesh.ipv6Prefix.";
      }
      {
        assertion = network.EnableIPv6 or true;
        message = "Jellyfin ingress reaches Jellyfin over the IPv6 mesh. Do not disable idr.jellyfin.settings.network.EnableIPv6.";
      }
      {
        # Whether any other entry covers the mesh address shows only at runtime.
        assertion =
          network.LocalNetworkAddresses
          == []
          || lib.any (address: builtins.match "([0-9.]+|::1)(/[0-9]+)?" address == null) network.LocalNetworkAddresses;
        message = "Jellyfin ingress reaches Jellyfin over the IPv6 mesh, but idr.jellyfin.settings.network.LocalNetworkAddresses lists only IPv4 or loopback addresses. Leave it empty or include the mesh interface.";
      }
      {
        assertion =
          parsed
          != null
          && (publicPort == null || lib.toInt publicPort <= 65535)
          && lib.elemAt parsed 3 == base;
        message = ''
          Jellyfin ingress needs exactly one "all=" entry, or without one exactly one "external=" entry, in idr.jellyfin.settings.network.PublishedServerUriBySubnet.
          Its value must be https://<host>[:<port>][<BaseUrl>][/], with the same path as settings.network.BaseUrl ("${base}") and no percent-encoding, query or fragment.
        '';
      }
    ];
    idr.jellyfin.settings.network.KnownProxies = lib.mkIf meshed (map (name:
      top.idr-lib.meshRange {
        inherit (mesh) ipv6Prefix;
        inherit (gateway name) id;
      })
    ingress.gateways);
    idr.mesh.peers = lib.mkIf meshed (lib.mkMerge (map (name: {
        ${(gateway name).id}.inbound.jellyfin-http = {
          proto = "tcp";
          inherit port;
        };
      })
      ingress.gateways));
    idr.envoy.gateways = lib.mkIf meshed (lib.genAttrs ingress.gateways (name: {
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
