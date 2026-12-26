top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.forwardProxy;
  name = "idr-forward-proxy";
  listenerName = port:
    if port == toString cfg.port
    then name
    else "${name}-${port}";
  grants = lib.concatLists (lib.mapAttrsToList (id: ports:
    lib.mapAttrsToList (port: client: {
      inherit id port client;
      resource = "${listenerName port}-${id}";
    })
    ports)
  cfg.clients);
  grantsByPort = builtins.groupBy (grant: grant.port) grants;
  decrypts = client: client.tls or false;
  tlsGrants = lib.filter (grant: decrypts grant.client) grants;
  published = grant:
    lib.any (entry:
      entry.proto
      == "tcp"
      && (let
        port = lib.toInt grant.port;
      in
        if lib.isInt entry.port
        then port == entry.port
        else entry.port.from <= port && port <= entry.port.to))
    config.idr.network.published;
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  settings = client: group: lib.filterAttrs (_: value: value != null && value != []) ((client.envoy or {}).${group} or {});
  addressFilter = import ./forward-proxy-addresses.nix {
    inherit lib;
    inherit (cfg) blockedDestinations;
  };
  dnsCache = resource: client: let
    config =
      {
        dns_lookup_family = "ALL";
        resolved_address_filter = addressFilter;
        # Like the bootstrap's resolver, with Envoy's most threads: a single
        # one would let a client's unanswered name hold up its other lookups.
        # Envoy repeats a temporary failure at once until the query times
        # out, while glibc has already asked each nameserver: a few retries
        # keep names that fail fast from looping on every thread.
        typed_dns_resolver_config = {
          name = "envoy.network.dns_resolver.getaddrinfo";
          typed_config =
            typed "network.dns_resolver.getaddrinfo.v3.GetAddrInfoDnsResolverConfig"
            // {
              num_resolver_threads = 10;
              num_retries = 3;
            };
        };
      }
      // settings client "dnsCache";
    # Envoy shares a cache by name and configuration. Give changed settings
    # a different name so they can load while the previous cache drains.
    version = builtins.substring 0 12 (builtins.hashString "sha256" (builtins.toJSON config));
  in
    config
    // {
      name = "${resource}-${version}";
    };
  dfpFilter = resource: client: extra: {
    name = "envoy.filters.http.dynamic_forward_proxy";
    typed_config =
      typed "filters.http.dynamic_forward_proxy.v3.FilterConfig"
      // {
        dns_cache_config = dnsCache resource client;
      }
      // extra;
  };
  router = {
    name = "envoy.filters.http.router";
    typed_config = typed "filters.http.router.v3.Router";
  };
  cluster = resource: client: extra:
    {connect_timeout = "5s";}
    // settings client "cluster"
    // {
      name = resource;
      lb_policy = "CLUSTER_PROVIDED";
      cluster_type = {
        name = "envoy.clusters.dynamic_forward_proxy";
        typed_config =
          typed "clusters.dynamic_forward_proxy.v3.ClusterConfig"
          // {dns_cache_config = dnsCache resource client;}
          // extra;
      };
    };
  # Decrypted requests leave over TLS. Upgrades use HTTP/1.1.
  httpsName = resource: http1:
    "${resource}-https"
    + lib.optionalString http1 "1";
  httpsCluster = resource: client: http1: let
    verifyUpstream = client.tlsVerifyUpstream or true;
  in
    cluster resource client (lib.optionalAttrs (!verifyUpstream) {allow_insecure_cluster_options = true;})
    // {
      name = httpsName resource http1;
      transport_socket = {
        name = "envoy.transport_sockets.tls";
        typed_config =
          typed "transport_sockets.tls.v3.UpstreamTlsContext"
          // lib.optionalAttrs verifyUpstream {
            common_tls_context.validation_context.trusted_ca.filename = "${cfg.caBundle}";
          };
      };
      typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
        typed "upstreams.http.v3.HttpProtocolOptions"
        // {
          upstream_http_protocol_options = {
            auto_sni = true;
            auto_san_validation = verifyUpstream;
          };
        }
        // (
          if http1
          then {explicit_http_config.http_protocol_options = {};}
          else {
            auto_config = {
              http_protocol_options = {};
              http2_protocol_options = {};
            };
          }
        );
    };
  # The internal listener that decrypts a grant's tunnels, and its cluster.
  tlsName = resource: "${resource}-tls";
  # Each tunnel holds a connection to the internal listener, within the grant's
  # limits.
  tlsCluster = resource: client:
    lib.filterAttrs (field: _: field == "circuit_breakers") (settings client "cluster")
    // {
      name = tlsName resource;
      type = "STATIC";
      connect_timeout = "1s";
      load_assignment = {
        cluster_name = tlsName resource;
        endpoints = [{lb_endpoints = [{endpoint.address.envoy_internal_address.server_listener_name = tlsName resource;}];}];
      };
      transport_socket = {
        name = "envoy.transport_sockets.internal_upstream";
        typed_config =
          typed "transport_sockets.internal_upstream.v3.InternalUpstreamTransport"
          // {
            transport_socket = {
              name = "envoy.transport_sockets.raw_buffer";
              typed_config = typed "transport_sockets.raw_buffer.v3.RawBuffer";
            };
          };
      };
    };
  upgrade = {upgrade_type = "CONNECT";};
  connectMatch.connect_matcher = {};
  httpMatch.prefix = "/";
  connect = resource: {
    cluster = resource;
    timeout = "0s";
    upgrade_configs = [(upgrade // {connect_config = {};})];
  };
  # The PROXY header tells the internal listener the client's mesh address,
  # which Coraza sees as the request's source.
  connectTls = resource: {
    cluster = tlsName resource;
    timeout = "0s";
    upgrade_configs = [(upgrade // {connect_config.proxy_protocol_config.version = "V2";})];
  };
  # Like tunnels, plain HTTP responses can stream for long; the connection
  # manager's stream_idle_timeout still ends stalled ones.
  http = resource: {
    cluster = resource;
    timeout = "0s";
    upgrade_configs = [(upgrade // {enabled = false;})];
  };
  # Destination ports that a grant may reach, besides HTTPS on 443 and,
  # with allowHttp, plain HTTP on 80. null lifts the restriction.
  connectPorts = client:
    if client.allPorts
    then null
    else lib.unique ([443] ++ client.ports);
  httpPorts = client:
    if client.allPorts
    then null
    else lib.unique ([80] ++ client.ports);
  portPattern = ports:
    if ports == null
    then "[0-9]{1,5}"
    else "(" + lib.concatStringsSep "|" (map toString ports) + ")";
  # Envoy's HTTP/1 codec sets :authority from the CONNECT or absolute-form
  # request target. The route and dynamic forward proxy use that same field.
  # Keep its port intact and do not rewrite the authority. An authority
  # without a port means the scheme's default port, if there is one.
  authority = client: ports: defaultPort: let
    suffix =
      if defaultPort != null
      then "(?::${portPattern ports})?"
      else ":${portPattern ports}";
  in
    map (string_match: {
      name = ":authority";
      inherit string_match;
    }) (
      if client.allowPublic
      then [
        {
          safe_regex.regex =
            ''(?i:[a-z0-9][a-z0-9.-]*|\[[0-9a-f:.]+\])''
            + suffix;
        }
      ]
      else
        lib.concatMap (hostname:
          if ports == null
          then [
            {
              safe_regex.regex =
                "(?i:${lib.replaceStrings ["."] ["\\."] hostname})"
                + suffix;
            }
          ]
          else
            map (exact: {
              inherit exact;
              ignore_case = true;
            }) (lib.concatMap (port:
              ["${hostname}:${toString port}"] ++ lib.optional (port == defaultPort) hostname)
            ports))
        client.hostnames
    );
  refused = map (match: {
    inherit match;
    direct_response.status = 403;
  }) [connectMatch httpMatch];
  routes = resource: client:
    map (header: {
      match = connectMatch // {headers = [header];};
      route =
        if decrypts client
        then connectTls resource
        else connect resource;
    }) (authority client (connectPorts client) null)
    ++ lib.optionals client.allowHttp (map (header: {
      match =
        httpMatch
        // {
          headers = [
            header
            {
              name = ":scheme";
              string_match.exact = "http";
            }
          ];
        };
      route = http resource;
    }) (authority client (httpPorts client) 80))
    ++ refused;
  # A decrypted request must pass the grant's policy by its own authority.
  decryptedRoutes = resource: client: let
    authorities = authority client (connectPorts client) 443;
  in
    map (header: {
      match =
        httpMatch
        // {
          headers = [
            header
            {
              name = "upgrade";
              present_match = true;
            }
          ];
        };
      route = {
        cluster = httpsName resource true;
        timeout = "0s";
      };
    })
    authorities
    ++ map (header: {
      match = httpMatch // {headers = [header];};
      route = {
        cluster = httpsName resource false;
        timeout = "0s";
      };
    })
    authorities
    ++ refused;
  manager = client: fields: {
    name = "envoy.filters.network.http_connection_manager";
    typed_config =
      lib.recursiveUpdate
      (typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
        // {
          use_remote_address = true;
          skip_xff_append = true;
        }
        // fields)
      (settings client "httpConnectionManager");
  };
  virtualHost = routes: {
    inherit name routes;
    domains = ["*"];
    request_headers_to_remove = ["proxy-authorization" "proxy-connection" "x-envoy-external-address"];
  };
  chain = resource: client: {
    name = resource;
    filter_chain_match.direct_source_prefix_ranges = [client.source];
    filters = [
      (manager client {
        stat_prefix = resource;
        codec_type = "HTTP1";
        upgrade_configs = [upgrade];
        http_protocol_options.allow_absolute_url = true;
        route_config = {
          name = resource;
          virtual_hosts = [(virtualHost (routes resource client))];
        };
        http_filters =
          # A grant with passwords asks its callers for one of them.
          lib.optional (client.users or null != null) {
            name = "envoy.filters.http.basic_auth";
            typed_config =
              typed "filters.http.basic_auth.v3.BasicAuth"
              // {
                inherit (client) users;
                authentication_header = "proxy-authorization";
              };
          }
          ++
          # The tunnel's target, which the internal listener's connection
          # carries: its decrypted requests go there, and so do the tunnels
          # that it passes through.
          lib.optional (decrypts client) {
            name = "envoy.filters.http.set_filter_state";
            typed_config =
              typed "filters.http.set_filter_state.v3.Config"
              // {
                on_request_headers = [
                  {
                    object_key = "envoy.upstream.dynamic_host";
                    # Hashable, so that tunnels to different targets never
                    # share a connection pool, and with it a target.
                    factory_key = "envoy.hashable_string";
                    format_string.text_format_source.inline_string = "%REQ(:authority)%";
                    shared_with_upstream = "ONCE";
                  }
                ];
              };
          }
          ++ [(dfpFilter resource client {}) router];
      })
    ];
  };
  # The certificates of a grant's names: issued ones for its hostnames, or
  # for any name, the signer's, which Envoy asks for by the server name.
  certificates = grant:
    if grant.client.allowPublic
    then {
      custom_tls_certificate_selector = {
        name = "envoy.tls.certificate_selectors.on_demand_secret";
        typed_config =
          typed "transport_sockets.tls.cert_selectors.on_demand_secret.v3.Config"
          // {
            config_source = {
              resource_api_version = "V3";
              api_config_source = {
                api_type = "DELTA_GRPC";
                transport_api_version = "V3";
                grpc_services = [
                  {
                    envoy_grpc.cluster_name = config.idr.envoy.signer.cluster;
                    initial_metadata = [
                      {
                        key = "idr-proxy-client";
                        value = grant.id;
                      }
                    ];
                  }
                ];
              };
            };
            certificate_mapper = {
              name = "envoy.tls.certificate_mappers.sni";
              # Not a host name, which the signer refuses.
              typed_config = typed "transport_sockets.tls.cert_mappers.sni.v3.SNI" // {default_value = "_";};
            };
          };
      };
    }
    else {
      tls_certificate_sds_secret_configs = map (hostname: {name = "tls:${hostname}";}) grant.client.hostnames;
    };
  decryptName = resource: "${resource}-decrypt";
  passName = resource: "${resource}-pass";
  tunnelAuthority = {
    name = "envoy.filters.http.lua";
    typed_config =
      typed "filters.http.lua.v3.Lua"
      // {
        default_source_code.inline_string = ''
          local function hostname(name)
            return name and (name:lower():gsub("%.$", ""))
          end

          local function authority(value, default_port)
            if not value or value == "" then
              return nil, nil
            end
            local host, port = value:match("^(.+):(%d+)$")
            if host then
              return hostname(host), tonumber(port)
            end
            return hostname(value), default_port
          end

          function envoy_on_request(handle)
            local info = handle:streamInfo()
            local target = info:filterState():get("envoy.upstream.dynamic_host")
            local target_host, target_port = authority(target)
            local host, port = authority(handle:headers():get(":authority"), 443)
            if not target_host or not target_port or target_host ~= host or target_port ~= port
                or target_host ~= hostname(info:requestedServerName()) then
              handle:respond({[":status"] = "403"}, "")
            end
          end
        '';
      };
  };
  decryptChain = grant: let
    inherit (grant) resource client;
  in {
    name = decryptName resource;
    transport_socket = {
      name = "envoy.transport_sockets.tls";
      typed_config =
        typed "transport_sockets.tls.v3.DownstreamTlsContext"
        // {
          common_tls_context = {alpn_protocols = ["h2" "http/1.1"];} // certificates grant;
        }
        # The on-demand selector refuses session resumption.
        // lib.optionalAttrs client.allowPublic {
          disable_stateless_session_resumption = true;
          disable_stateful_session_resumption = true;
        };
    };
    filters = [
      (manager client {
        stat_prefix = decryptName resource;
        codec_type = "AUTO";
        upgrade_configs = [{upgrade_type = "websocket";}];
        route_config = {
          name = decryptName resource;
          virtual_hosts = [(virtualHost (decryptedRoutes resource client))];
        };
        http_filters = [tunnelAuthority (dfpFilter resource client {allow_dynamic_host_from_filter_state = true;}) router];
      })
    ];
  };
  # To the tunnel's target, which the filter state names, as it is.
  passChain = resource: client: {
    name = passName resource;
    filters = [
      {
        name = "envoy.filters.network.sni_dynamic_forward_proxy";
        typed_config =
          typed "filters.network.sni_dynamic_forward_proxy.v3.FilterConfig"
          // {
            dns_cache_config = dnsCache resource client;
            port_value = 443;
          };
      }
      {
        name = "envoy.filters.network.tcp_proxy";
        typed_config =
          typed "filters.network.tcp_proxy.v3.TcpProxy"
          // {
            stat_prefix = passName resource;
            cluster = resource;
          };
      }
    ];
  };
  # Decrypt TLS with a server name from the grant and an HTTP ALPN offer.
  # Some HTTPS clients omit ALPN, so let the HTTP codec handle those too.
  tlsMatcher = resource: client: let
    predicate = input: value_match: {
      single_predicate = {
        input = {
          name = input;
          typed_config = typed "matching.common_inputs.network.v3.${input}";
        };
        inherit value_match;
      };
    };
    tls = predicate "TransportProtocolInput" {exact = "tls";};
    # The matcher's regexes name their engine.
    regex = pattern: {
      safe_regex = {
        google_re2 = {};
        regex = pattern;
      };
    };
    serverName = predicate "ServerNameInput" (regex (
      if client.allowPublic
      then ".+"
      else "(?i:${lib.concatMapStringsSep "|" (lib.replaceStrings ["."] ["\\."]) client.hostnames})"
    ));
    alpn = pattern: predicate "ApplicationProtocolInput" (regex pattern);
    to = chain: {
      action = {
        name = chain;
        typed_config = {
          "@type" = "type.googleapis.com/google.protobuf.StringValue";
          value = chain;
        };
      };
    };
    httpAlpn.or_matcher.predicate = [
      (alpn ".*'(h2|http/1\\.1)'.*")
      {not_matcher = alpn ".+";}
    ];
  in
    {
      matcher_list.matchers = [
        {
          predicate.and_matcher.predicate = [tls serverName httpAlpn];
          on_match = to (decryptName resource);
        }
      ];
    }
    // lib.optionalAttrs client.tlsPassthrough {on_no_match = to (passName resource);};
  tlsListener = grant:
    {
      name = tlsName grant.resource;
      internal_listener = {};
      listener_filters = [
        {
          name = "envoy.filters.listener.proxy_protocol";
          typed_config = typed "filters.listener.proxy_protocol.v3.ProxyProtocol";
        }
        {
          name = "envoy.filters.listener.tls_inspector";
          typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
        }
      ];
      filter_chains = [(decryptChain grant)] ++ lib.optional grant.client.tlsPassthrough (passChain grant.resource grant.client);
      filter_chain_matcher = tlsMatcher grant.resource grant.client;
    }
    # A protocol whose server speaks first sends nothing to inspect: it
    # passes through after a while.
    // lib.optionalAttrs grant.client.tlsPassthrough {
      listener_filters_timeout = "2s";
      continue_on_listener_filters_timeout = true;
    };
in {
  options.idr.forwardProxy = {
    enable = lib.mkEnableOption "a restricted mesh-only Envoy forward proxy";
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 3128;
      description = "TCP listener port for grants configured through idr.envoy.gateways.<name>.egress.forwardProxy.";
    };
    blockedDestinations = mkOption {
      type = types.listOf (types.strMatching "[0-9a-fA-F:.]+(/[0-9]{1,3})?");
      default = [];
      example = ["203.0.113.10" "2001:db8:42::/48"];
      description = ''
        Additional IP addresses or CIDRs to deny in the forward proxy's
        DNS caches, such as internal routes that use public address space.
      '';
    };
    caBundle = mkOption {
      type = types.path;
      default = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      defaultText = lib.literalExpression ''"''${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"'';
      description = "PEM bundle of the CAs that destinations of decrypted requests must have certificates of.";
    };
    clients = mkOption {
      type = types.attrsOf (types.mkOptionType {
        name = "forward-proxy-client";
        description = "a mesh peer's forward proxy grants keyed by listener port";
        check = lib.isAttrs;
        # Instances with the same mesh identity must agree on all their grants.
        merge = lib.mergeEqualOption;
      });
      default = {};
      internal = true;
      description = "Mesh source ranges and destination policy from imported workload gateway modules.";
    };
    listeners = mkOption {
      type = types.listOf types.str;
      default = lib.optionals cfg.enable (map listenerName (lib.attrNames grantsByPort));
      readOnly = true;
      internal = true;
      description = "The forward proxy's outer HTTP listeners.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.idr.mesh.enable && config.idr.mesh.ipv6Prefix != null;
        message = "idr.forwardProxy requires idr.mesh.id and idr.mesh.enable = true in a configured mesh cluster.";
      }
      {
        assertion = !(lib.any published grants);
        message = "idr.forwardProxy listener ports must stay off idr.network.links.physical.publish.";
      }
      {
        assertion = tlsGrants == [] || config.idr.envoy.caSecret != null;
        message = "Forward proxy grants with tls need idr.envoy.caSecret on their gateway, whose CA issues the certificates.";
      }
    ];

    idr.network.dns.upstream = lib.mkDefault "physical";
    idr.network.links.physical.routes = top.idr-lib.uplinkRoutes (top.idr-lib.portRules (
      lib.optional (grants != []) {
        proto = "tcp";
        port = 443;
      }
      ++ lib.optional (lib.any (grant: grant.client.allowHttp) grants) {
        proto = "tcp";
        port = 80;
      }
      ++ lib.optional (lib.any (grant: grant.client.allPorts) grants) {
        proto = "tcp";
        port = {
          from = 1;
          to = 65535;
        };
      }
      ++ map (port: {
        proto = "tcp";
        inherit port;
      }) (lib.unique (lib.concatMap (grant: grant.client.ports) grants))
    ));

    idr.envoy = _: {
      # Both stay while the proxy is on: adding them later to the bootstrap
      # would start a new Envoy, which drains every client's tunnels.
      bootstrap_extensions = [
        {
          name = "envoy.bootstrap.internal_listener";
          typed_config = typed "bootstrap.internal_listener.v3.InternalListener";
        }
      ];
      signer = {
        enable = true;
        issue = lib.any (grant: grant.client.allowPublic) tlsGrants;
        clients = lib.unique (map (grant: grant.id) (lib.filter (grant: grant.client.allowPublic) tlsGrants));
      };
      issued = lib.concatMap (grant: lib.optionals (!grant.client.allowPublic) grant.client.hostnames) tlsGrants;
      # Coraza inspects a client's requests on its proxy listeners by their
      # mesh source, and on its internal listeners, which only it reaches.
      sources = lib.mapAttrs (id: ports: {
        listeners = map listenerName (lib.attrNames ports);
        boundListeners = lib.concatMap (port: lib.optional (decrypts ports.${port}) (tlsName "${listenerName port}-${id}")) (lib.attrNames ports);
      }) (lib.filterAttrs (_: ports: ports != {}) cfg.clients);
      resources = lib.mkIf (grants != []) {
        listeners =
          lib.mapAttrsToList (port: portGrants: {
            name = listenerName port;
            address.socket_address = {
              address = "::";
              port_value = lib.toInt port;
            };
            filter_chains = map (grant: chain grant.resource grant.client) portGrants;
          })
          grantsByPort
          ++ map tlsListener tlsGrants;
        # Each grant has its own DNS cache and upstream connection limits.
        clusters =
          map (grant: cluster grant.resource grant.client {}) grants
          ++ lib.concatMap (grant: [
            (tlsCluster grant.resource grant.client)
            (httpsCluster grant.resource grant.client false)
            (httpsCluster grant.resource grant.client true)
          ])
          tlsGrants;
      };
    };
  };
}
