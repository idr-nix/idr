# The settings and contributions of one egress connection.
{
  top,
  lib,
  mesh,
}: path: egress: let
  inherit (lib) mkOption types;
  meshId = mesh.id;
in {
  options = {
    domains = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["api.openai.com"];
      description = ''
        Domains that this service resolves to the egress, as in the mesh's
        peer `names`.
      '';
    };
    tls = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["api.openai.com"];
      description = ''
        Of `domains`, those that this service calls over HTTPS. For each, the
        egress has a certificate as the Envoy secret `tls:<domain>`, which this
        service trusts. Refer to the secret in the TLS transport socket of
        this service's filter chain on the egress's HTTPS listener. The
        egress must set `idr.envoy.caSecret`.
      '';
    };
    listeners = mkOption {
      type = types.listOf types.str;
      default = ["http"] ++ lib.optional (egress.tls != []) "https";
      defaultText = lib.literalMD ''`["http"]` when `tls` is empty and `["http" "https"]` otherwise'';
      description = ''
        Names of the listeners this service uses on the egress. The egress
        must define each selected listener. On the egress, a filter chain
        that this service defines without
        `filter_chain_match.direct_source_prefix_ranges` takes this service's
        connections; one that names sources takes those.
      '';
    };
    envoy = mkOption {
      type = types.deferredModule;
      default = {};
      description = ''
        Envoy configuration to merge into the egress's `idr.envoy`. The
        application can define filter chains and their match conditions on
        shared listeners, as well as route tables and clusters. Refer to
        secrets by their names in `secrets`. idr also evaluates it
        alone to know this service's filter chains, so they must not depend on
        the egress's own configuration.
      '';
    };
  };
  peer = {
    names = egress.domains;
    trust = lib.optional (egress.tls != []) "ca";
  };
  assertions = [
    {
      assertion = lib.all (domain: lib.elem domain egress.domains) egress.tls;
      message = "${path}.tls may list only domains of ${path}.domains.";
    }
  ];

  gatewayConfig = {
    config,
    options,
    ...
  }: let
    # This service's own filter chains name a listener too, without its
    # address.
    listenerNames = map (listener: listener.name or null) (lib.filter (listener: listener ? address) config.idr.envoy.resources.listeners);
    missing = lib.subtractLists listenerNames egress.listeners;
    # The ports of the listeners that this service uses, which it may
    # connect to on the egress.
    inbound = lib.concatMap (listener:
      lib.concatMap (address: let
        socket = address.socket_address or {};
      in
        lib.optional (lib.isInt (socket.port_value or null)) {
          proto = lib.toLower (socket.protocol or "tcp");
          port = socket.port_value;
        })
      ([(listener.address or {})] ++ map (additional: additional.address or {}) (listener.additional_addresses or [])))
    (lib.filter (listener: lib.elem (listener.name or null) egress.listeners) config.idr.envoy.resources.listeners);
    # This service's filter chains that name no sources, as
    # `[listener, chain]` in JSON: its configuration for the egress alone tells
    # them, as the egress's merges them with others'.
    unsourced =
      lib.concatMap (listener:
        map (chain: builtins.toJSON [(listener.name or "") chain.name]) (lib.filter (chain:
          lib.isString (chain.name or null)
          && lib.elem (chain.filter_chain_match.direct_source_prefix_ranges or null) [null []])
        (listener.filter_chains or [])))
      # At the option's location, where lists merge by name as on the egress.
      (lib.evalModules {
        prefix = ["idr" "envoy"];
        modules = options.idr.envoy.type.getSubModules ++ [{_module.args.name = "envoy";} egress.envoy];
      })
    .config
    .resources
    .listeners;
  in {
    assertions = [
      {
        assertion = missing == [];
        message = "The egress lacks listeners required by service ${meshId}: ${lib.concatStringsSep ", " missing}.";
      }
    ];
    idr.mesh.peers.${meshId}.inbound = inbound;
    idr.envoy = _: {
      imports = [egress.envoy];
      issued = egress.tls;
      sources = {
        ${meshId} = {
          range = top.idr-lib.envoySourceRange mesh;
          chains = unsourced;
          inherit (egress) coraza corazaRoutes listeners;
        };
      };
    };
  };
}
