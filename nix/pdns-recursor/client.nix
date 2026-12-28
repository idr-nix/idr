top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  unit = config.systemd.unitName;
  routes = lib.filter (c: c.forward != []) (lib.attrValues config.idr.pdns-recursor-client);
  upstreams = lib.listToAttrs (map (c: lib.nameValuePair c.listen "${c.host}:${toString c.port}") routes);
  proxy = "${unit}-recursor.service";
  target = c: {
    upstream = unit;
    nameservers = [c.listen];
  };
  listener = flags: lib.mapAttrs (ip: _: "${top.idr-lib.normalizeHost ip}:53${flags}") upstreams;
in {
  _class = "service";
  key = toString ./client.nix;

  options.idr.pdns-recursor-client = mkOption {
    default = {};
    description = "Resolvers available to this application through imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = mkOption {
          type = types.strMatching "[0-9a-f]{12}[.]mesh";
          readOnly = true;
          description = "Mesh DNS name of the ready resolver instances.";
        };
        port = mkOption {
          type = types.port;
          readOnly = true;
          description = "Resolver port for TCP and UDP queries.";
        };
        forward = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          example = ["internal.example.com"];
          description = ''
            DNS suffixes for the namespace's resolver to forward to this peer.
            Use "." for other names. An empty list leaves only direct queries.
          '';
        };
        listen = mkOption {
          type = types.addCheck types.str (ip: ip == "::1" || (lib.hasPrefix "127." ip && top.idr-lib.isIPv4 ip));
          default = "127.0.0.53";
          description = "Loopback address on port 53 for forwarding. Choose a different address for each forwarder in this namespace.";
        };
      };
    });
  };

  config = lib.mkIf (routes != []) {
    assertions = [
      {
        assertion =
          lib.allUnique (map (c: c.listen) routes)
          && lib.all (c: lib.all (d: d != "mesh" && !lib.hasSuffix ".mesh" d) c.forward) routes;
        message = "Forward DNS on ${unit} with distinct loopback addresses and keep the mesh zone local.";
      }
    ];
    idr.network.dns = lib.mkMerge (map (c:
      (lib.optionalAttrs (lib.elem "." c.forward) (target c))
      // {zones = lib.genAttrs (lib.remove "." c.forward) (_: target c);})
    routes);
    systemd.service = {
      wants = [proxy];
      after = [proxy];
    };

    # CoreDNS forwards to numeric addresses. Resolve the mesh name on
    # demand and start a fresh UDP session for each DNS query.
    services.recursor = {
      imports = [top.self.modules.service.nginx];
      idr.network.join = unit;
      idr.nginx.settings.stream = {
        resolver = "[${config.idr.network.resolver}] ipv4=off";
        resolver_timeout = "2s";
        map."$server_addr $recursor" = upstreams;
        server = {
          tcp = {
            listen = listener "";
            proxy_pass = "$recursor";
          };
          udp = {
            listen = listener " udp reuseport";
            proxy_pass = "$recursor";
            proxy_requests = 1;
            proxy_responses = 1;
            proxy_buffer_size = "64k";
            proxy_timeout = "5s";
          };
        };
      };
    };
  };
}
