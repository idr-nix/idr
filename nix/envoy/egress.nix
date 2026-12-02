# The settings and contributions of one egress connection.
{
  top,
  lib,
  mesh,
}: path: id: egress: let
  inherit (lib) mkOption types;
  meshId = mesh.id;
  forwardProxy = egress.forwardProxy;
  namedProxies = egress.forwardProxies;
  hasProxyPolicy = proxy: proxy.allowPublic || proxy.hostnames != [];
  usesForwardProxy = hasProxyPolicy forwardProxy;
  proxies = lib.attrValues namedProxies ++ lib.optional usesForwardProxy forwardProxy;
  dnsLabel = "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?";
  # The gateway imports this service's declaration independently of whether
  # the client's system is built, so both systems check the grant.
  proxyPolicyAssertions = path: proxy: required: [
    {
      assertion = !(proxy.allowPublic && proxy.hostnames != []);
      message = "Choose one of ${path}.allowPublic and ${path}.hostnames.";
    }
    {
      assertion = lib.allUnique proxy.ports;
      message = "Each destination port in ${path}.ports must be different.";
    }
    {
      assertion = hasProxyPolicy proxy || (!required && !proxy.allowHttp && !proxy.allPorts && proxy.ports == [] && !proxy.tlsPassthrough && proxy.tlsVerifyUpstream);
      message = "${path} requires a forward proxy destination policy to grant access.";
    }
    {
      assertion = !proxy.tlsPassthrough || proxy.tls;
      message = "${path}.tlsPassthrough needs ${path}.tls.";
    }
    {
      assertion = proxy.tlsVerifyUpstream || proxy.tls;
      message = "Disabling ${path}.tlsVerifyUpstream needs ${path}.tls.";
    }
  ];
  forwardProxyAssertions =
    [
      {
        assertion = lib.allUnique (map (proxy: proxy.port) proxies);
        message = "Each forward proxy configured in ${path} for service ${toString meshId} must use a different listener port.";
      }
      {
        assertion = proxies == [] || (meshId != id && mesh.ipv6Prefix != null);
        message = "A forward proxy client needs its own mesh ID and a different gateway mesh ID for ${path}.";
      }
      {
        assertion = proxies == [] || !mesh.internet.enable;
        message = "A forward proxy client must have idr.mesh.internet.enable disabled.";
      }
    ]
    ++ proxyPolicyAssertions "${path}.forwardProxy" forwardProxy false
    ++ lib.concatLists (lib.mapAttrsToList (name: proxy: proxyPolicyAssertions "${path}.forwardProxies.${name}" proxy true) namedProxies);
  proxyOptions = {
    allowPublic = lib.mkEnableOption "forward proxy access to arbitrary public destinations from this workload";
    hostnames = mkOption {
      type = types.listOf (types.strMatching "${dnsLabel}([.]${dnsLabel})*[.]?");
      default = [];
      example = ["api.example.com"];
      description = ''
        Exact DNS hostnames this workload may request through the forward
        proxy, matched case-insensitively. Use this or `allowPublic`.
      '';
    };
    allowHttp = lib.mkEnableOption "plaintext HTTP forwarding to port 80 from this workload";
    ports = mkOption {
      type = types.listOf (types.ints.between 1 65535);
      default = [];
      example = [8443 9443];
      description = ''
        Destination ports that this grant may reach, besides HTTPS on 443
        and, with `allowHttp`, plain HTTP on 80. The tunnels still filter
        the resolved addresses.
      '';
    };
    allPorts = lib.mkEnableOption "TCP tunnels and HTTP to any destination port from this workload";
    tls = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Decrypt this grant's HTTPS tunnels with the egress's CA, which the
        workload then trusts. The gateway applies the destination policy and
        `coraza` to each decrypted request. Set to false to tunnel
        TLS directly to the destination.
      '';
    };
    tlsPassthrough = lib.mkEnableOption ''
      passing tunnels that `tls` cannot decrypt, such as other protocols and
      HTTPS without a server name, through without inspection'';
    tlsVerifyUpstream = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Verify the certificate chain and hostname when the gateway opens a
        TLS connection to a destination of this grant. The egress CA issues
        the certificate that the workload verifies on its connection to the gateway.
      '';
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 3128;
      description = ''
        Mesh listener port for this proxy on the gateway. The port of the
        single `forwardProxy` grant must match the gateway's
        `idr.forwardProxy.port`.
      '';
    };
    envoy = mkOption {
      type = types.submodule (import ./forward-proxy-settings.nix {inherit lib;});
      default = {};
      description = "Native Envoy settings for this client's connection manager, upstream cluster and DNS cache.";
    };
    url = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      description = "URL to pass to a proxy-aware client for this grant.";
    };
  };
  proxyUrl = port: "http://${id}.mesh:${toString port}";
  proxyGrant = proxy: {
    inherit (proxy) allowPublic allowHttp allPorts envoy ports tls tlsPassthrough tlsVerifyUpstream;
    # Clients send the name without the root's trailing dot.
    hostnames = lib.sort lib.lessThan (lib.unique (map (hostname: lib.toLower (lib.removeSuffix "." hostname)) proxy.hostnames));
    source = top.idr-lib.envoySourceRange mesh;
  };
  proxyInbound = proxy: {
    proto = "tcp";
    inherit (proxy) port;
  };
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
        must define each selected listener. Set this to `[]` for forward proxy
        access alone. On the egress, a filter chain that this service defines without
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
    forwardProxy = proxyOptions;
    forwardProxies = mkOption {
      type = types.attrsOf (types.submodule ({config, ...}: {
        options = proxyOptions;
        config.url = proxyUrl config.port;
      }));
      default = {};
      description = ''
        Named forward proxy grants for this workload on this gateway. Each grant
        uses a different listener port and provides its URL.
      '';
    };
  };
  config.forwardProxy.url =
    if usesForwardProxy
    then proxyUrl forwardProxy.port
    else null;
  peer = {
    names = egress.domains;
    trust = lib.optional (egress.tls != [] || lib.any (proxy: proxy.tls) proxies) "ca";
  };
  assertions =
    forwardProxyAssertions
    ++ [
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
    declaredListeners =
      # At the option's location, where lists merge by name as on the egress.
      (lib.evalModules {
        prefix = ["idr" "envoy"];
        modules = options.idr.envoy.type.getSubModules ++ [{_module.args.name = "envoy";} egress.envoy];
      })
      .config
      .resources
      .listeners;
    unsourced = lib.concatMap (listener:
      map (chain: builtins.toJSON [(listener.name or "") chain.name]) (lib.filter (chain:
        lib.isString (chain.name or null)
        && lib.elem (chain.filter_chain_match.direct_source_prefix_ranges or null) [null []])
      (listener.filter_chains or [])))
    declaredListeners;
  in {
    assertions = [
      {
        assertion = missing == [];
        message = "The egress lacks listeners required by service ${meshId}: ${lib.concatStringsSep ", " missing}.";
      }
      {
        assertion = proxies == [] || config.idr.forwardProxy.enable;
        message = "The egress for service ${meshId} must enable idr.forwardProxy to serve its forward proxies.";
      }
      {
        assertion = !usesForwardProxy || config.idr.forwardProxy.port == forwardProxy.port;
        message = "The egress for service ${meshId} must set idr.forwardProxy.port to ${toString forwardProxy.port} to serve ${path}.forwardProxy.";
      }
    ];
    idr.mesh.peers.${meshId}.inbound = inbound ++ map proxyInbound proxies;
    idr.forwardProxy.clients = lib.mkIf (proxies != []) {
      ${meshId} = lib.listToAttrs (map (proxy: lib.nameValuePair (toString proxy.port) (proxyGrant proxy)) proxies);
    };
    idr.envoy = _: {
      imports = [egress.envoy];
      issued = egress.tls;
      sources = {
        ${meshId} = {
          range = top.idr-lib.envoySourceRange mesh;
          chains = unsourced;
          inherit (egress) coraza corazaRoutes;
          listeners = lib.unique (egress.listeners ++ lib.filter lib.isString (map (listener: listener.name or null) declaredListeners));
        };
      };
    };
  };
}
