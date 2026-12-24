# What nix-grpc-store farms add to the Envoy gateway that balances them, each
# under its name: the clients' routes under the farm's domains in the
# gateway's route table, a listener for the farm's own nodes and one for mesh
# services, the active scheduler among the candidates, and the builders of
# each system as the scheduler lists them. Calls to the active scheduler
# reach it by the health of its gRPC service nix.scheduler; a build reaches
# the builder that the scheduler picked, by x-nix-worker; anything else a
# builder of its system, by x-nix-system. The routes, clusters and tunnels
# follow nix-grpc-store's own balancer, nixos/lb.nix.
#
# The mesh alone tells the farm's own: only the gateway reaches a node's
# port, and only the members the nodes' listener, all without TLS. A node
# takes a call without a token for one of the farm's own, so the gateway
# forwards a client's call only with one.
#
# With `tls.mesh.enable`, for clients with certificates: the gateway
# authenticates to the nodes with its own mesh certificate,
# `spiffe://<id>.mesh/<spiffe>`, and verifies theirs against the authority
# of their own trust domain, `<node id>.mesh`, which it reads from the mesh's
# SPIFFE bundle map. It forwards what it verified of a client in
# x-forwarded-client-cert, never what a client sent, and a client's token as
# it came. The nodes admit the gateway, the members and the tunnelled
# builders by identities of their own: a client whose forwarded identity is
# one of them is refused.
#
# Either way, only the nodes' listeners reach WorkerSession, and only the
# gateway itself reads the scheduler's list of builders.
#
# What the nodes admit comes from the nodes themselves: the gateway imports
# their `idr.nix-grpc-store.farm.module`, which sets the domains, the
# scheduler, the members, the SPIFFE paths and the tunnelled builders' names
# here.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  farms = config.idr.nix-grpc-store-farm;
  meshId = config.idr.mesh.id;
  inherit (top.idr-lib) isSecret;
  inherit (import ./types.nix {inherit lib;}) tunnelName tunnelSpiffeId;
  file = types.either types.path top.idr-lib.types.secret;
  meshId' = types.strMatching "[0-9a-f]{12}";
  port = types.ints.between 1 65535;
  typed = type: {"@type" = "type.googleapis.com/${type}";};

  # Envoy's mesh certificate and what verifies peers by a SPIFFE bundle map.
  inherit (config.idr.envoy) meshTls;
  inherit (meshTls) bundles;
  ownCertificate = meshTls.certificate;
  spiffeValidation = meshTls.validation;
  # Each resource that verifies by a map has the secret to itself, named
  # after its whole configuration, as `meshTls.validation` asks.
  withOwnSpiffeSecret = resource: resource (builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON (resource ""))));
  uris = ids:
    map (id: {
      san_type = "URI";
      matcher.exact = id;
    })
    ids;
  # RE2, for Envoy's matchers and CEL: a literal, a builder's name as
  # nix-grpc-daemon takes it, and a glob of names with what `*` stands for.
  regex = lib.escapeRegex;
  segment = "[A-Za-z0-9._-]+";
  glob = star: lib.replaceStrings ["." "*"] ["\\." star];
  # A glob of names as the nodes read them from a forwarded subject, where a
  # backslash before a character stands for the character.
  escapedGlob = star: name:
    lib.concatMapStrings (character:
      if character == "*"
      then star
      else "\\\\?${regex character}")
    (lib.stringToCharacters name);

  # A backend that has gone, which Envoy has not noticed yet, got nothing:
  # another may take the call.
  retryDeadHost = {
    retry_on = "connect-failure,refused-stream";
    num_retries = 2;
    retry_host_predicate = [
      {
        name = "envoy.retry_host_predicates.previous_hosts";
        typed_config = typed "envoy.extensions.retry.host.previous_hosts.v3.PreviousHostsPredicate";
      }
    ];
    host_selection_retry_max_attempts = 3;
  };
  # A gateway that has just started lacks its builders' tunnels for some
  # seconds. A connection that fails sent nothing to a builder.
  awaitTunnel = {
    retry_on = "connect-failure";
    num_retries = 10;
    retry_back_off = {
      base_interval = "0.5s";
      max_interval = "2s";
    };
  };
  grpcPrefix = prefix: {
    inherit prefix;
    grpc = {};
  };
  refuse = prefix: {
    match = grpcPrefix prefix;
    direct_response.status = 404;
  };
  address = port: {
    socket_address = {
      address = "::";
      port_value = port;
      ipv4_compat = true;
    };
  };
  # A chain of a private listener, for the services
  # that may reach it: an Envoy that serves other services too picks a
  # chain by the connection's source.
  chainOf = name: ids: {
    inherit name;
    filter_chain_match.direct_source_prefix_ranges = map (id:
      top.idr-lib.envoySourceRange {
        # An assertion refuses a gateway without one.
        ipv6Prefix = toString config.idr.mesh.ipv6Prefix;
        inherit id;
      })
    ids;
  };
  # Under a domain at whatever port: a client names the port of its address,
  # unless that is 443.
  withPorts = lib.concatMap (domain: [domain "${domain}:*"]);

  # x-forwarded-client-cert as Envoy sets it, and as the nodes read it: the
  # first common name of the subject, and a single URI, quoted or not.
  forwardedName = pattern: "(.*;)?Subject=\"(.*,)?CN=(${pattern})(,|\").*";
  # Within one entry of the subject, past escaped characters.
  inEntry = "([^,\"\\\\]|\\\\.)*";
  anyName = forwardedName ".*";
  forwardedUri = pattern: "(.*;)?URI=\"?${pattern}\"?(;.*)?";
  # Envoy writes a URI as it is, which can look like other fields: a pattern
  # that admits follows the fields in Envoy's order. By and Hash have no
  # quotes, the subject escapes its own, and the URIs follow it.
  ownFields = "([^\";]*;)*";
  # A common name as the subject's first entry, as a tunnel takes it.
  leadingName = pattern: "${ownFields}Subject=\"CN=(${pattern})(,|\").*";
  # The URI of a certificate that has a single one.
  soleUri = pattern: "${ownFields}Subject=\"([^\"\\\\]|\\\\.)*\";URI=\"?${pattern}\"?";
  refuseIdentity = pattern: {
    match =
      grpcPrefix "/"
      // {
        headers = [
          {
            name = "x-forwarded-client-cert";
            string_match.safe_regex.regex = pattern;
          }
        ];
      };
    direct_response = {
      status = 403;
      body.inline_string = "a client's certificate may not name the farm's own nodes or builders";
    };
  };
  # Without mesh certificates, a node takes a call without a token for one
  # of the farm's own. A client's call is forwarded only with exactly one
  # bearer token, as nix-grpc-daemon reads it, which the node then judges:
  # every forwarding route asks for it, so that a call without one meets no
  # route. Several authorization headers are one value with commas to Envoy,
  # which this refuses.
  withToken = route:
    if route ? route
    then
      route
      // {
        match =
          route.match
          // {
            headers =
              route.match.headers or []
              ++ [
                {
                  name = "authorization";
                  string_match.safe_regex.regex = "Bearer [A-Za-z0-9._~+/-]+=*";
                }
              ];
          };
      }
    else route;
  unauthenticated = {
    match.prefix = "/";
    direct_response = {
      status = 401;
      body.inline_string = "the farm takes a client's call with a bearer token";
    };
  };
  # Clients' certificates: of an authority, or each of the authority of its
  # SPIFFE ID's trust domain.
  clientValidation = tls: key:
    if tls.clientCaFile != null
    then {validation_context.trusted_ca.filename = "${tls.clientCaFile}";}
    else if tls.clientSpiffeBundlesFile != null
    then {validation_context_sds_secret_config = spiffeValidation "${tls.clientSpiffeBundlesFile}" key;}
    else {};
  ownSystem = "%CEL(re.extract(request.headers['x-envoy-reverse-tunnel-cluster-id'], r'^([a-z0-9_]+-[a-z0-9]+)$', r'\\1'))%";

  certificate = name: certFile: keyFile: {
    inherit name;
    tls_certificate = {
      certificate_chain = asData certFile;
      private_key = asData keyFile;
    };
  };
  # A file as Envoy reads it: a runtime secret as idr's Envoy passes it, a
  # path as it is.
  asData = value:
    if value == null
    then null
    else if isSecret value
    then value
    else {filename = "${value}";};
  # Whether a file would be in the store, which every user reads. A Nix path
  # would be copied there, so its location is not interpolated to tell.
  exposed = value:
    if value == null
    then false
    else if isSecret value
    then lib.hasPrefix "${builtins.storeDir}/" (toString value.path)
    else lib.isPath value || lib.hasPrefix "${builtins.storeDir}/" (toString value);

  # What one farm adds to the gateway.
  farmOf = name: cfg: let
    # The farm's resources among those of its Envoy.
    named = resource: "nix-grpc-${name}-${resource}";
    where = "idr.nix-grpc-store-farm.${name} of service ${meshId}";
    mesh = cfg.tls.mesh.enable;
    members = map (id: "spiffe://${id}.mesh/${cfg.memberSpiffe}") cfg.members;

    # To the farm's nodes: as the balancer, to exactly these identities.
    upstreamTls = key: identities:
      lib.optionalAttrs mesh {
        transport_socket = {
          name = "envoy.transport_sockets.tls";
          typed_config =
            typed "envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext"
            // {
              common_tls_context = {
                alpn_protocols = ["h2"];
                tls_certificate_sds_secret_configs = [ownCertificate];
                combined_validation_context = {
                  default_validation_context.match_typed_subject_alt_names = uris identities;
                  validation_context_sds_secret_config = spiffeValidation bundles key;
                };
              };
            };
        };
      };
    http2 = {
      # Streams last hours; Envoy's defaults would refuse the next ones.
      circuit_breakers.thresholds = [
        {
          max_connections = 1000000;
          max_pending_requests = 1000000;
          max_requests = 1000000;
          max_retries = 1000000;
        }
      ];
      typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
        typed "envoy.extensions.upstreams.http.v3.HttpProtocolOptions"
        // {
          explicit_http_config.http2_protocol_options = {
            max_concurrent_streams = cfg.maxStreams;
            connection_keepalive = {
              interval = "30s";
              timeout = "10s";
            };
          };
        };
    };
    healthCheck = service: {
      timeout = "2s";
      interval = cfg.healthCheckInterval;
      no_traffic_interval = cfg.healthCheckInterval;
      # A scheduler that has just taken over gets calls within a second.
      unhealthy_interval = "1s";
      unhealthy_edge_interval = "1s";
      unhealthy_threshold = 2;
      healthy_threshold = 1;
      grpc_health_check = lib.optionalAttrs (service != "") {service_name = service;};
    };
    manager = name: extra: {
      name = "envoy.filters.network.http_connection_manager";
      typed_config =
        typed "envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager"
        // {
          stat_prefix = name;
          codec_type = "HTTP2";
          # Builds stream for hours without a word.
          stream_idle_timeout = "0s";
          http2_protocol_options =
            {
              max_concurrent_streams = cfg.maxStreams;
              connection_keepalive = {
                interval = "10s";
                timeout = "5s";
              };
            }
            // import ./windows.nix;
          # What Envoy verified of the client, and nothing that it sent.
          forward_client_cert_details = "SANITIZE_SET";
          rds.route_config_name = name;
          http_filters = [
            {
              name = "envoy.filters.http.router";
              typed_config = typed "envoy.extensions.filters.http.router.v3.Router";
            }
          ];
          access_log = lib.optional cfg.accessLog {
            name = "envoy.access_loggers.stderr";
            typed_config =
              typed "envoy.extensions.access_loggers.stream.v3.StderrAccessLog"
              // {
                log_format.text_format_source.inline_string = "listener=${name} peer=%DOWNSTREAM_REMOTE_ADDRESS% method=%REQ(:PATH)% grpc=%GRPC_STATUS% upstream=%UPSTREAM_HOST% subject=\"%DOWNSTREAM_PEER_SUBJECT%\" uri=\"%DOWNSTREAM_PEER_URI_SAN%\" flags=%RESPONSE_FLAGS% ms=%DURATION%\n";
              };
          };
        }
        // extra;
    };

    # The clients' listeners, with their names among Envoy's resources.
    frontends = lib.mapAttrsToList (label: listener:
      listener
      // {
        listenerName = named "client-${label}";
        certificateName = named "client-${label}-server";
        option = "listeners.${label}";
      })
    cfg.listeners;

    sched = named "sched";
    workerCluster = s: named s;
    ordered = lib.filter (s: s != cfg.defaultSystem) cfg.systems ++ lib.optional (lib.elem cfg.defaultSystem cfg.systems) cfg.defaultSystem;
    tunnelTls = cfg.tunnel.tls;
    # Only complete tunnel settings make tunnels; assertions name what lacks.
    tunnels = cfg.tunnel.port != null && (names != [] || spiffeId != null) && tunnelTls.certFile != null && tunnelTls.keyFile != null && tunnelTls.upstream.caFile != null && tunnelTls.upstream.certFile != null && tunnelTls.upstream.keyFile != null;
    tunnelledSystems = lib.subtractLists cfg.systems cfg.tunnel.systems;
    inherit (cfg.tunnel) names spiffeId;
    # A builder's certificate: of the tunnels' authority, and, without
    # names, with a SPIFFE ID of the prefix and one more segment. A
    # certificate with a common name is known by it, as the builder names
    # itself, and opens no tunnel unless `names` lists it.
    tunnelValidation =
      {trusted_ca.filename = "${tunnelTls.upstream.caFile}";}
      // lib.optionalAttrs (names == []) {
        match_typed_subject_alt_names = [
          {
            san_type = "URI";
            matcher.safe_regex.regex = "^${regex spiffeId}${segment}$";
          }
        ];
      };
    # The builder's name, as nix-grpc-daemon takes it from its certificate:
    # the common name if `names` lists it, or what follows the prefix in a
    # SPIFFE ID of a certificate without one. Nothing, which refuses the
    # tunnel, otherwise.
    peerName = let
      byName =
        if names == []
        then "''"
        else "re.extract(connection.subject_peer_certificate, r'^CN=(${lib.concatMapStringsSep "|" (glob "[^,+/\\\\]*") names})(,|$)', r'\\1')";
      bySpiffeId = "re.extract(connection.uri_san_peer_certificate, r'^${regex spiffeId}(${segment})$', r'\\1')";
    in
      if spiffeId == null
      then "%CEL(${byName})%"
      else "%CEL(connection.subject_peer_certificate.startsWith('CN=') ? ${byName} : ${bySpiffeId})%";

    # The identities that the farm's nodes admit as its own: the balancer,
    # the members and tunnelled builders. A client is none of them, even
    # with a certificate that names one.
    farmIdentities =
      lib.optional (names != []) (forwardedName (lib.concatMapStringsSep "|" (escapedGlob inEntry) names))
      ++ map (id: forwardedUri (regex id)) ([meshTls.identity] ++ members)
      # One more segment, as the nodes' rule takes it.
      ++ lib.optional (spiffeId != null) (forwardedUri "${regex spiffeId}[^;/\"]+");
    # Who may register through the tunnels' nodes listener, as a tunnel
    # names them: a certificate with a common name by that name, one without
    # by its SPIFFE ID. Each pattern admits; null refuses.
    builderIdentities =
      lib.optional (names != []) {
        pattern = leadingName (lib.concatMapStringsSep "|" (glob "[^,\"\\\\]*") names);
        admit = true;
      }
      ++ [
        {
          pattern = anyName;
          admit = false;
        }
      ]
      ++ lib.optional (spiffeId != null) {
        pattern = soleUri "${regex spiffeId}${segment}";
        admit = true;
      };

    serverTlsFor = listener: {
      tls_certificate_sds_secret_configs = [
        (
          if listener.tls.certFile == null && mesh
          then ownCertificate
          else {name = listener.certificateName;}
        )
      ];
    };
    # What tunnelled builders verify at the tunnels' ports.
    tunnelServerTls.tls_certificate_sds_secret_configs = [{name = named "tunnel-server";}];
    systemRoutes = s: {
      match =
        grpcPrefix "/"
        // lib.optionalAttrs (s != cfg.defaultSystem) {
          headers = [
            {
              name = "x-nix-system";
              string_match.exact = s;
            }
          ];
        };
      route = {
        cluster = workerCluster s;
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = retryDeadHost;
      };
    };
    # A tunnelled builder is known by a name, a dialled one by IP:port.
    tunnelRoute = {
      match =
        grpcPrefix "/"
        // {
          headers = [
            {
              name = "x-nix-worker";
              present_match = true;
            }
            {
              name = "x-nix-worker";
              string_match.safe_regex.regex = "^.+:[0-9]+$";
              invert_match = true;
            }
          ];
        };
      route = {
        cluster = named "tunnelled";
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = awaitTunnel;
      };
    };
    tunnelledSystemRoute = s: {
      match =
        grpcPrefix "/"
        // {
          headers = [
            {
              name = "x-nix-system";
              string_match.exact = s;
            }
            {
              name = "x-nix-worker";
              present_match = false;
            }
          ];
        };
      route = {
        cluster = named "tunnelled-system";
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = awaitTunnel;
      };
    };
    defaultTunnelRoute = {
      match = grpcPrefix "/";
      route = {
        cluster = named "tunnelled-system";
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = awaitTunnel;
      };
      request_headers_to_add = [
        {
          header = {
            key = "x-nix-system";
            value = cfg.defaultSystem;
          };
          append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
        }
      ];
    };
    schedulerRoute = {
      match = grpcPrefix "/nix.remote.Scheduler/";
      route = {
        cluster = sched;
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = retryDeadHost;
      };
    };
    workerSessionRoute = {
      match = grpcPrefix "/nix.remote.Scheduler/WorkerSession";
      route = {
        cluster = sched;
        timeout = "0s";
        idle_timeout = "0s";
        retry_policy = retryDeadHost;
      };
    };
    tunnelCluster = cluster: hostId:
      {
        name = cluster;
        connect_timeout = "5s";
        lb_policy = "CLUSTER_PROVIDED";
        cluster_type = {
          name = "envoy.clusters.reverse_connection";
          typed_config =
            typed "envoy.extensions.clusters.reverse_connection.v3.ReverseConnectionClusterConfig"
            // {
              cleanup_interval = "60s";
              host_id_format = hostId;
            };
        };
        transport_socket = {
          name = "envoy.transport_sockets.tls";
          typed_config =
            typed "envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext"
            // {
              common_tls_context = {
                alpn_protocols = ["h2"];
                tls_certificate_sds_secret_configs = [{name = named "tunnel-client";}];
                validation_context = tunnelValidation;
              };
            };
        };
      }
      // http2;
    tunnelChain = protocol: validation: {
      filter_chain_match.application_protocols = [protocol];
      transport_socket = {
        name = "envoy.transport_sockets.tls";
        typed_config =
          typed "envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext"
          // {
            require_client_certificate = true;
            common_tls_context =
              tunnelServerTls
              // {
                alpn_protocols = [protocol];
                validation_context = tunnelValidation;
              };
          };
      };
      filters = [
        {
          name = "envoy.filters.network.reverse_tunnel";
          typed_config = typed "envoy.extensions.filters.network.reverse_tunnel.v3.ReverseTunnel" // {inherit validation;};
        }
      ];
    };

    listeners =
      map (listener:
        withOwnSpiffeSecret (key: {
          name = listener.listenerName;
          address = address listener.port;
          filter_chains = [
            ((
                if listener.publish
                then {}
                else chainOf listener.listenerName listener.clients
              )
              // {
                filters = [
                  (manager listener.listenerName {
                    rds.route_config_name = named "clients";
                    set_current_client_cert_details = listener.tls.clientCertDetails;
                  })
                ];
                transport_socket = {
                  name = "envoy.transport_sockets.tls";
                  typed_config =
                    typed "envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext"
                    // {
                      # The SPIFFE validator requires a certificate
                      # independently of this flag.
                      require_client_certificate = false;
                      common_tls_context = serverTlsFor listener // {alpn_protocols = ["h2"];} // clientValidation listener.tls key;
                    };
                };
              })
          ];
        }))
      frontends
      ++ [
        (withOwnSpiffeSecret (key: {
          name = named "nodes";
          address = address cfg.nodesPort;
          filter_chains = [
            (chainOf (named "nodes") cfg.members
              // {
                filters = [
                  (manager (named "nodes") (lib.optionalAttrs mesh {
                    set_current_client_cert_details.uri = true;
                  }))
                ];
              }
              // lib.optionalAttrs mesh {
                transport_socket = {
                  name = "envoy.transport_sockets.tls";
                  typed_config =
                    typed "envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext"
                    // {
                      require_client_certificate = true;
                      common_tls_context = {
                        alpn_protocols = ["h2"];
                        tls_certificate_sds_secret_configs = [ownCertificate];
                        combined_validation_context = {
                          default_validation_context.match_typed_subject_alt_names = uris members;
                          validation_context_sds_secret_config = spiffeValidation bundles key;
                        };
                      };
                    };
                };
              })
          ];
        }))
      ]
      # Mesh services, which the nodes take as they take each other, or, with
      # mesh certificates, as callers without one.
      ++ lib.optional (cfg.meshClients.port != null) {
        name = named "mesh-clients";
        address = address cfg.meshClients.port;
        filter_chains = [
          (chainOf (named "mesh-clients") cfg.meshClients.services
            // {filters = [(manager (named "mesh-clients") {})];})
        ];
      }
      ++ lib.optionals tunnels [
        {
          name = named "tunnels";
          address = address cfg.tunnel.port;
          listener_filters = [
            {
              name = "envoy.filters.listener.tls_inspector";
              typed_config = typed "envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
            }
          ];
          filter_chains = [
            (tunnelChain "nix-tunnel" {
              node_id_format = "${peerName}/%REQ(x-nix-instance)%";
              tenant_id_format = peerName;
            })
            (tunnelChain "nix-tunnel-any" {
              node_id_format = "any/${peerName}/%REQ(x-nix-instance)%";
              cluster_id_format = ownSystem;
              tenant_id_format = peerName;
            })
          ];
        }
        {
          # Tunnelled builders reach the scheduler here, by their certificates
          # of the tunnels' authority.
          name = named "tunnel-nodes";
          address = address cfg.tunnel.nodesPort;
          filter_chains = [
            {
              transport_socket = {
                name = "envoy.transport_sockets.tls";
                typed_config =
                  typed "envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext"
                  // {
                    require_client_certificate = true;
                    common_tls_context =
                      tunnelServerTls
                      // {
                        alpn_protocols = ["h2"];
                        validation_context = tunnelValidation;
                      };
                  };
              };
              filters = [
                (manager (named "tunnel-nodes") {
                  # The subject also tells a certificate with a common name.
                  set_current_client_cert_details = {
                    subject = true;
                    uri = spiffeId != null;
                  };
                })
              ];
            }
          ];
        }
      ];

    clientRoutes =
      [
        # The balancer alone reads the scheduler's list of builders, over its
        # own connection.
        (refuse "/envoy.service.endpoint.v3.EndpointDiscoveryService/")
        # Builders join through the nodes' listener only.
        (refuse "/nix.remote.Scheduler/WorkerSession")
        schedulerRoute
      ]
      ++ lib.optional tunnels tunnelRoute
      ++ map tunnelledSystemRoute (lib.optionals tunnels tunnelledSystems)
      ++ map systemRoutes ordered
      # Calls for no system of the dialled builders, when the default is one
      # that only tunnelled builders have.
      ++ lib.optional (tunnels && !(lib.elem cfg.defaultSystem cfg.systems)) defaultTunnelRoute;
    clientTable = name: routes: {
      name = named name;
      virtual_hosts = [
        {
          name = named name;
          domains = ["*"];
          inherit routes;
        }
      ];
    };
    routes =
      # Under the farm's domains in the gateway's own route table, whose
      # listener verifies no client: whatever names one never reaches a node.
      lib.optional (cfg.domains != []) {
        name = cfg.routes;
        virtual_hosts = [
          {
            name = named "clients";
            domains = withPorts cfg.domains;
            request_headers_to_remove = ["x-forwarded-client-cert"];
            routes =
              if mesh
              then clientRoutes
              else map withToken clientRoutes ++ [unauthenticated];
          }
        ];
      }
      ++ lib.optional (frontends != []) (clientTable "clients" (map refuseIdentity farmIdentities ++ clientRoutes))
      ++ lib.optional (cfg.meshClients.port != null) (clientTable "mesh-clients" clientRoutes)
      ++ [
        {
          name = named "nodes";
          virtual_hosts = [
            {
              name = named "nodes";
              domains = ["*"];
              routes = [workerSessionRoute (refuse "/")];
            }
          ];
        }
      ]
      ++ lib.optional tunnels {
        name = named "tunnel-nodes";
        virtual_hosts = [
          {
            name = named "tunnel-nodes";
            domains = ["*"];
            routes =
              map (admitted: let
                header = {
                  match.headers = [
                    {
                      name = "x-forwarded-client-cert";
                      string_match.safe_regex.regex = admitted.pattern;
                    }
                  ];
                };
              in
                if admitted.admit
                then lib.recursiveUpdate workerSessionRoute header
                else lib.recursiveUpdate (refuse "/") header)
              builderIdentities
              ++ [(refuse "/")];
          }
        ];
      };

    clusters =
      map (s:
        withOwnSpiffeSecret (key:
          {
            name = workerCluster s;
            type = "EDS";
            connect_timeout = "5s";
            # A builder gets no more calls once the scheduler drops it.
            ignore_health_on_host_removal = true;
            common_lb_config.update_merge_window = "0s";
            load_balancing_policy.policies = [
              {
                typed_extension_config = {
                  name = "envoy.load_balancing_policies.override_host";
                  typed_config =
                    typed "envoy.extensions.load_balancing_policies.override_host.v3.OverrideHost"
                    // {
                      override_host_sources = [{header = "x-nix-worker";}];
                      fallback_policy.policies = [
                        {
                          typed_extension_config = {
                            name = "envoy.load_balancing_policies.least_request";
                            typed_config = typed "envoy.extensions.load_balancing_policies.least_request.v3.LeastRequest";
                          };
                        }
                      ];
                    };
                };
              }
            ];
            health_checks = [(healthCheck "")];
            eds_cluster_config = {
              service_name = s;
              eds_config = {
                resource_api_version = "V3";
                # Envoy starts none of its listeners before its clusters have
                # their hosts, for which it would wait 15 seconds while no
                # scheduler answers: the gateway serves others too.
                initial_fetch_timeout = "1s";
                api_config_source = {
                  api_type = "GRPC";
                  transport_api_version = "V3";
                  grpc_services = [{envoy_grpc.cluster_name = sched;}];
                };
              };
            };
          }
          // upstreamTls key members
          // http2))
      cfg.systems
      ++ lib.optionals tunnels [
        (tunnelCluster (named "tunnelled") "%REQ(x-nix-worker)%")
        (tunnelCluster (named "tunnelled-system") "%REQ(x-nix-system)%")
      ];

    # The scheduler's cluster is the source of the builders' clusters, which
    # Envoy takes only from a cluster of its bootstrap that names its hosts:
    # the candidates' instances, by the mesh name of their service.
    staticClusters = [
      (withOwnSpiffeSecret (key:
        {
          name = sched;
          type = "STRICT_DNS";
          dns_lookup_family = "V6_ONLY";
          connect_timeout = "5s";
          # Only one candidate serves at a time: never all of them.
          health_checks = [(healthCheck "nix.scheduler")];
          common_lb_config.healthy_panic_threshold.value = 0;
          load_assignment = {
            cluster_name = sched;
            endpoints = [
              {
                lb_endpoints = [
                  {
                    endpoint.address.socket_address = {
                      address = "${cfg.scheduler.id}.mesh";
                      port_value = cfg.scheduler.port;
                    };
                  }
                ];
              }
            ];
          };
        }
        // upstreamTls key ["spiffe://${cfg.scheduler.id}.mesh/${cfg.memberSpiffe}"]
        // http2))
    ];

    secrets =
      lib.concatMap (listener: lib.optional (listener.tls.certFile != null) (certificate listener.certificateName listener.tls.certFile listener.tls.keyFile)) frontends
      ++ lib.optionals tunnels [
        (certificate (named "tunnel-server") tunnelTls.certFile tunnelTls.keyFile)
        (certificate (named "tunnel-client") tunnelTls.upstream.certFile tunnelTls.upstream.keyFile)
      ];
    # The files that may be secrets.
    files =
      lib.concatMap (listener: [listener.tls.certFile listener.tls.keyFile]) frontends
      ++ [tunnelTls.certFile tunnelTls.keyFile tunnelTls.upstream.certFile tunnelTls.upstream.keyFile];
    unpaired = lib.filter (id: let
      peer = config.idr.mesh.peers.${id} or null;
    in
      peer == null || (peer.psk == null && peer.etcd == null))
    (cfg.members ++ cfg.meshClients.services ++ lib.concatMap (listener: listener.clients) frontends);
  in {
    inherit listeners routes clusters staticClusters secrets;
    optionalIngressListeners = map (listener: listener.listenerName) (lib.filter (listener: listener.clients == []) frontends);
    secretsUsed = lib.filter isSecret files;
    ports =
      map (listener: listener.port) frontends
      ++ [cfg.nodesPort]
      ++ lib.optional (cfg.meshClients.port != null) cfg.meshClients.port
      ++ lib.optionals (cfg.tunnel.port != null) [cfg.tunnel.port cfg.tunnel.nodesPort];

    assertions =
      [
        {
          assertion = lib.length (lib.unique (lib.attrValues cfg.memberAccess)) <= 1;
          message = "${where}: the farm's services ${lib.concatStringsSep ", " (lib.attrNames cfg.memberAccess)} tell their callers apart differently, by accessRules, anonymousRole, networkTrust, trustClients or oidc: one would refuse a client that another admits. Give them the same.";
        }
        {
          assertion = cfg.systems != [] || cfg.tunnel.systems != [];
          message = "${where}: systems is empty, and no tunnel.systems: the balancer would reach no builder.";
        }
        {
          assertion = cfg.systems ++ cfg.tunnel.systems == [] || lib.elem cfg.defaultSystem (cfg.systems ++ cfg.tunnel.systems);
          message = "${where}: defaultSystem ${cfg.defaultSystem} is in neither systems nor tunnel.systems: calls without a known x-nix-system, such as queries and uploads, would reach no builder.";
        }
        {
          assertion = cfg.tunnel.port == null || tunnels;
          message = "${where}: tunnel.port needs tunnel.names or tunnel.spiffeId, tunnel.tls.certFile and tunnel.tls.keyFile, which tunnelled builders verify, and tunnel.tls.upstream.caFile, tunnel.tls.upstream.certFile and tunnel.tls.upstream.keyFile.";
        }
        {
          assertion = cfg.tunnel.port != null -> cfg.tunnel.sources != [];
          message = "${where}: tunnel.port requires at least one builder address or network in tunnel.sources.";
        }
        {
          assertion = (tunnelTls.certFile == null) == (tunnelTls.keyFile == null) && (tunnelTls.upstream.certFile == null) == (tunnelTls.upstream.keyFile == null);
          message = "${where}: under tunnel.tls and tunnel.tls.upstream, certFile and keyFile go together.";
        }
        {
          assertion = spiffeId == null || builtins.match "spiffe://([^/]*\\.)?mesh/.*" spiffeId == null;
          message = "${where}: tunnel.spiffeId must not be of one of the mesh's trust domains, which end in .mesh.";
        }
        {
          assertion = cfg.tunnel.systems == [] || cfg.tunnel.port != null;
          message = "${where}: tunnel.systems needs tunnel.port.";
        }
        {
          assertion = !exposed tunnelTls.keyFile && !exposed tunnelTls.upstream.keyFile;
          message = "${where}: tunnel.tls.keyFile or tunnel.tls.upstream.keyFile would be in the Nix store; use a runtime secret or a string path outside the store.";
        }
        {
          assertion = cfg.listeners == {} || mesh;
          message = "${where}: listeners are for clients with certificates, which need tls.mesh.enable on the farm's nodes: they take a client's certificate only from a gateway that they verify. Clients with tokens come by the farm's domains, and mesh services by its meshClients.";
        }
        {
          assertion = (cfg.meshClients.port != null) == (cfg.meshClients.services != []);
          message = "${where}: meshClients.port and meshClients.services go together.";
        }
        {
          assertion = unpaired == [];
          message = "${where}: the gateway has no psk for ${lib.concatStringsSep ", " unpaired}: import each member's idr.nix-grpc-store.farm.module, and give each of meshClients.services and listeners.<name>.clients a psk in idr.mesh.peers.";
        }
      ]
      ++ lib.concatMap (listener: let
        inherit (listener) tls option;
      in [
        {
          assertion = listener.publish -> listener.sources != [];
          message = "${where}: ${option}.publish requires at least one client address or network in ${option}.sources.";
        }
        {
          assertion = (tls.certFile == null) == (tls.keyFile == null);
          message = "${where}: ${option}.tls.certFile and ${option}.tls.keyFile go together.";
        }
        {
          assertion = tls.clientCaFile == null || tls.clientSpiffeBundlesFile == null;
          message = "${where}: ${option}.tls.clientCaFile and ${option}.tls.clientSpiffeBundlesFile exclude each other: Envoy verifies clients against one of them.";
        }
        {
          assertion = !exposed tls.keyFile;
          message = "${where}: ${option}.tls.keyFile would be in the Nix store; use a runtime secret or a string path outside the store.";
        }
      ])
      frontends;

    peers =
      [
        (lib.genAttrs cfg.members (_: {
          inbound.${named "nodes"} = {
            proto = "tcp";
            port = cfg.nodesPort;
          };
          # The nodes' authorities, by which the gateway verifies them.
          trust = lib.mkIf mesh ["ca"];
          # Read too, so that a new authority reloads Envoy.
          shared = lib.mkIf mesh ["ca"];
        }))
      ]
      ++ map (listener:
        lib.genAttrs listener.clients (_: {
          inbound.${listener.listenerName} = {
            proto = "tcp";
            inherit (listener) port;
          };
        }))
      (frontends
        ++ lib.optional (cfg.meshClients.port != null) {
          inherit (cfg.meshClients) port;
          listenerName = named "mesh-clients";
          clients = cfg.meshClients.services;
        });
    publish = let
      # Report empty lists at the farm options before validating the publications.
      publishPort = sources: port:
        lib.mkIf (sources != []) {
          proto = "tcp";
          inherit port sources;
        };
      tunnelPort = publishPort cfg.tunnel.sources;
    in
      lib.listToAttrs (map (listener: lib.nameValuePair listener.listenerName (publishPort listener.sources listener.port)) (lib.filter (listener: listener.publish) frontends))
      // lib.optionalAttrs (cfg.tunnel.port != null) {
        ${named "tunnels"} = tunnelPort cfg.tunnel.port;
        ${named "tunnel-nodes"} = tunnelPort cfg.tunnel.nodesPort;
      };
  };

  built = lib.attrValues (lib.mapAttrs farmOf farms);
  gather = field: lib.concatMap (farm: farm.${field}) built;
  where = "idr.nix-grpc-store-farm of service ${meshId}";
  ports = gather "ports";
  meshFarms = lib.filterAttrs (_: farm: farm.tls.mesh.enable) farms;
  plainFarms = lib.filterAttrs (_: farm: !farm.tls.mesh.enable) farms;
  tunnelFarms = lib.filterAttrs (_: farm: farm.tunnel.port != null) farms;

  farmOptions = {config, ...}: {
    options = {
      domains = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Host names under which the gateway serves the farm to clients with tokens, in the route table `routes`. The `farm.module` of the scheduler's service sets them.";
      };
      routes = mkOption {
        type = types.str;
        default = "https";
        description = "The gateway's route table that takes the farm's domains, of a listener that verifies no client's certificate. The `farm.module` of the scheduler's service sets it, from its gateway entry's `ingress.routes`.";
      };
      meshClients = {
        port = mkOption {
          type = types.nullOr port;
          default = null;
          description = "Port, on the mesh only and without TLS, for `services`. The `farm.module` of the scheduler's service sets it.";
        };
        services = mkOption {
          type = types.listOf meshId';
          default = [];
          description = "Mesh services that use the farm at `port` without a credential. Each must also be a declared peer. The `farm.module` of the scheduler's service sets them.";
        };
      };
      tls.mesh.enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Know the farm's nodes by their mesh certificates, as they know the
          gateway by its own. The nodes take a client's certificate only
          from a gateway that they verify. Without it, the mesh alone
          identifies the farm's own, and the gateway forwards a client's
          call only with a bearer token. A node's `farm.module` sets it from the
          node's `tls.mesh.enable`, which every node of a farm has alike.
        '';
      };
      spiffe = mkOption {
        type = types.str;
        default = "nix-grpc-gateway";
        description = "Path of the gateway's SPIFFE ID, `spiffe://<mesh id>.mesh/<spiffe>`, which the farm's nodes trust as their proxy. A node's `farm.module` sets it.";
      };
      listeners = mkOption {
        default = {};
        description = ''
          Listeners of the farm's own for clients with certificates, by a
          name of your choice, on a farm whose nodes have `tls.mesh.enable`.
          Each has its own TCP port, publication, mesh clients and TLS
          configuration. All of them reach the farm's scheduler and every
          builder, tunnelled ones too. Clients with tokens come by the
          farm's domains.
        '';
        type = types.attrsOf (types.submodule ({config, ...}: {
          options = {
            port = mkOption {
              type = port;
              example = 50051;
              description = "TCP port of the listener.";
            };
            publish = mkOption {
              type = types.bool;
              default = config.sources != [];
              defaultText = lib.literalMD "true when `sources` is nonempty";
              description = "Publish the port on the machine's addresses.";
            };
            sources = mkOption {
              type = types.listOf types.nonEmptyStr;
              default = [];
              example = ["192.0.2.0/24"];
              description = "Client addresses or networks allowed to connect to the published port.";
            };
            clients = mkOption {
              type = types.listOf meshId';
              default = [];
              description = "Mesh services whose instances may reach the port over the mesh. Each must also be a declared peer.";
            };
            tls = {
              certFile = mkOption {
                type = types.nullOr file;
                default = null;
                description = "Certificate with its chain that clients verify, as a runtime secret or path. When null, the gateway's mesh certificate, for clients on the mesh.";
              };
              keyFile = mkOption {
                type = types.nullOr file;
                default = null;
                description = "Key of `certFile`, as a runtime secret.";
              };
              clientCaFile = mkOption {
                type = types.nullOr types.path;
                default = null;
                description = ''
                  PEM authorities for conventional client certificate validation.
                  Clients may also connect with a bearer token and no certificate.
                  Set `clientCertDetails.uri = true` to forward URI identities from
                  certificates issued by these authorities.
                '';
              };
              clientSpiffeBundlesFile = mkOption {
                type = types.nullOr types.path;
                default = null;
                example = "/run/idr-mesh/trust/spiffe.json";
                description = ''
                  A SPIFFE bundle map, in place of `clientCaFile`, as
                  nix-grpc-store reads one. A client's certificate must lead
                  to the authorities of the trust domain in its own SPIFFE
                  ID. The client has the role that the nodes' `spiffe://`
                  access rules give that ID. Envoy reads a changed map, of a
                  path outside the store, within seconds. It refuses a map
                  without trust domains. Only the mesh's own map,
                  `/run/idr-mesh/trust/spiffe.json`, restarts Envoy when its
                  first domain comes. Envoy's SPIFFE validation requires a
                  certificate from every client: give clients that use only
                  bearer tokens a listener of their own.
                '';
              };
              clientCertDetails = mkOption {
                default = {};
                example = {
                  subject = true;
                  uri = true;
                };
                description = ''
                  What of a client's verified certificate the nodes receive in
                  `x-forwarded-client-cert`, as Envoy's
                  `set_current_client_cert_details`: nix-grpc-store reads the
                  common name of `subject` and a single `uri`. A client whose
                  certificate names the balancer, a member or a tunnelled
                  builder, as the nodes admit them, is refused.
                '';
                type = types.submodule {
                  freeformType = types.attrsOf types.bool;
                  options = {
                    subject = mkOption {
                      type = types.bool;
                      default = config.tls.clientCaFile != null;
                      defaultText = lib.literalMD "true with `clientCaFile`";
                      description = "Forward the certificate's subject, whose common name the nodes' access rules match.";
                    };
                    uri = mkOption {
                      type = types.bool;
                      default = config.tls.clientSpiffeBundlesFile != null;
                      defaultText = lib.literalMD "true with `clientSpiffeBundlesFile`";
                      description = "Forward the certificate's URI names, of which the nodes take a single SPIFFE ID.";
                    };
                  };
                };
              };
            };
          };
        }));
      };
      nodesPort = mkOption {
        type = port;
        default = 50052;
        description = "Port of the listener through which the farm's builders reach the active scheduler, on the mesh only. A node's `farm.module` sets it.";
      };
      scheduler = {
        id = mkOption {
          type = meshId';
          description = "Mesh ID of the service whose instances are the scheduler candidates, as `<id>.mesh` resolves to those that take work. The `farm.module` of a node with the `scheduler` role sets it.";
        };
        port = mkOption {
          type = port;
          default = 50051;
          description = "The port of their `idr.nix-grpc-store.listen`.";
        };
      };
      members = mkOption {
        type = types.listOf meshId';
        default = [];
        description = "Mesh IDs of the farm's nodes, whose builders the balancer reaches and which may join through `nodesPort`. Each node's `farm.module` adds its service and the members that it names. The scheduler's service is always among them.";
        apply = members: lib.unique ([config.scheduler.id] ++ members);
      };
      memberAccess = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "A digest of what distinguishes a member's callers, by member: its `accessRules`, `anonymousRole`, `networkTrust`, `trustClients` and `oidc`. A node's `farm.module` sets it, and the farm's members must agree.";
      };
      memberSpiffe = mkOption {
        type = types.str;
        default = "nix-grpc-store";
        description = "Path of the nodes' SPIFFE IDs, their `idr.nix-grpc-store.tls.mesh.spiffe`. A node's `farm.module` sets it.";
      };
      systems = mkOption {
        type = types.listOf types.str;
        example = ["x86_64-linux" "aarch64-linux"];
        description = "The systems of the farm's dialled builders, each a cluster of the builders that offer it. The `farm.module` of the scheduler's service sets them.";
      };
      defaultSystem = mkOption {
        type = types.str;
        default = lib.head (config.systems ++ config.tunnel.systems);
        defaultText = lib.literalMD "the first of `systems`, or of `tunnel.systems`";
        description = "Where calls without a known `x-nix-system` go: queries, uploads and `builtin` builds.";
      };
      tunnel = {
        port = mkOption {
          type = types.nullOr port;
          default = null;
          description = "Published port for builders that connect with `tunnel.balancers` and receive builds through the tunnel. Only one farm on the gateway can have tunnels.";
        };
        nodesPort = mkOption {
          type = port;
          default = 50053;
          description = "Published port for tunnelled builders to reach their `scheduler`.";
        };
        sources = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          example = ["198.51.100.0/24"];
          description = "Builder addresses or networks allowed to reach both `tunnel.port` and `tunnel.nodesPort`.";
        };
        names = mkOption {
          type = types.listOf tunnelName;
          default = [];
          example = ["worker" "worker-*"];
          description = ''
            Which certificates of `tls.upstream.caFile` may open a tunnel, by
            common name, which then names the builder. `*` stands for any
            characters. The nodes admit these names as builders: their
            `farm.module` sets them here from their `farm.tunnel.names`.
          '';
          apply = lib.unique;
        };
        spiffeId = mkOption {
          type = types.nullOr tunnelSpiffeId;
          default = null;
          example = "spiffe://example.org/farm/worker/";
          description = ''
            Which certificates of `tls.upstream.caFile` without a common name
            may open a tunnel, by SPIFFE ID: this prefix followed by one more
            segment, which names the builder. The nodes' `farm.module` sets
            it here from their `farm.tunnel.spiffeId`.
          '';
        };
        tls = {
          certFile = mkOption {
            type = types.nullOr file;
            default = null;
            description = "Certificate with its chain that tunnelled builders verify at `port` and `nodesPort`, as a runtime secret or path.";
          };
          keyFile = mkOption {
            type = types.nullOr file;
            default = null;
            description = "Key of `certFile`, as a runtime secret.";
          };
          upstream = {
            certFile = mkOption {
              type = types.nullOr file;
              default = null;
              description = "The certificate that the balancer presents to tunnelled builders as their proxy, which they list in `trustedProxies`.";
            };
            keyFile = mkOption {
              type = types.nullOr file;
              default = null;
              description = "Key of `upstream.certFile`, as a runtime secret.";
            };
            caFile = mkOption {
              type = types.nullOr types.path;
              default = null;
              description = "PEM certificates of the authority of the tunnelled builders' certificates.";
            };
          };
        };
        systems = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Systems that only tunnelled builders offer: their queries and uploads go to one of them.";
        };
        threads = mkOption {
          type = types.ints.between 1 256;
          default = 4;
          description = "Worker threads of the gateway's whole Envoy, in place of one per CPU, so also those of its other listeners. Each uses only its own tunnels: at most the builders' `tunnel.count`.";
        };
      };
      maxStreams = mkOption {
        type = types.ints.positive;
        default = 1024;
        description = "HTTP/2 streams per connection, to the nodes and at the farm's own listeners. Keep it above clients' `max-builds`, 64 by default. The gateway's own listener has its own limit for the calls by the farm's domains.";
      };
      healthCheckInterval = mkOption {
        type = types.str;
        default = "5s";
        description = "How often Envoy asks the nodes for their health. Two misses remove one.";
      };
      accessLog = mkOption {
        type = types.bool;
        default = false;
        description = "Log a line per call at the farm's own listeners to the journal, with the client's certificate and the result. Calls by the farm's domains are in the log of the gateway's own listener, when it keeps one.";
      };
    };
  };
in {
  _class = "service";
  key = toString ./farm.nix;
  imports = [top.self.modules.service.envoy];

  options.idr.nix-grpc-store-farm = mkOption {
    default = {};
    description = ''
      The nix-grpc-store farms that the gateway balances, by the name that
      their nodes give in `idr.nix-grpc-store.farm.name`. Each node's
      `farm.module` sets what its farm's two sides must agree on. The
      gateway's role sets the rest.
    '';
    type = types.attrsOf (types.submodule farmOptions);
  };

  config = {
    idr.secrets-used = gather "secretsUsed";

    assertions =
      gather "assertions"
      ++ [
        {
          assertion = lib.allUnique ports;
          message = "${where}: its farms' ports must differ: ${lib.concatMapStringsSep ", " toString (lib.unique (lib.filter (taken: lib.count (other: other == taken) ports > 1) ports))} come twice. Farms that share the gateway take nodesPort and meshClients.port of their own, which their nodes give.";
        }
        # Envoy keeps every reverse tunnel in one registry, by the node and
        # the system that the builder sends: a farm would take another's
        # builders from it.
        {
          assertion = lib.length (lib.attrNames tunnelFarms) <= 1;
          message = "${where}: the farms ${lib.concatStringsSep ", " (lib.attrNames tunnelFarms)} have tunnel.port, which one farm of a gateway at most may have: Envoy keeps the tunnels of all in one registry, where one farm would take another's builders.";
        }
        # Nodes without mesh certificates take the gateway's calls without a
        # token for their own, and a builder reports any address to its
        # scheduler: one farm's calls could reach another's nodes.
        {
          assertion = lib.length (lib.attrNames plainFarms) <= 1;
          message = "${where}: the farms ${lib.concatStringsSep ", " (lib.attrNames plainFarms)} have no tls.mesh.enable on their nodes, which one farm of a gateway at most may lack: a builder of one could have the gateway send that farm's calls to another's nodes, which would take them for their own. Set tls.mesh.enable on the nodes of all but one, or give them gateways of their own.";
        }
        {
          assertion = lib.length (lib.unique (lib.mapAttrsToList (_: farm: farm.spiffe) meshFarms)) <= 1;
          message = "${where}: the farms ${lib.concatStringsSep ", " (lib.attrNames meshFarms)} know the gateway by different SPIFFE paths, but it has one mesh certificate: give their nodes the same farm.spiffe.";
        }
        {
          assertion = farms == {} || config.idr.mesh.ipv6Prefix != null;
          message = "${where}: the gateway needs idr.mesh.ipv6Prefix, by which it tells the farms' services apart.";
        }
      ];

    idr.mesh = {
      # A peer may be a member and a client too: its ports add up.
      peers = lib.mkMerge (gather "peers");
    };
    idr.network.links.physical.publish = lib.mkMerge (map (farm: farm.publish) built);

    idr.envoy = {
      optionalIngressListeners = gather "optionalIngressListeners";
      # The nodes know the gateway by its mesh certificate.
      meshTls = lib.mkIf (meshFarms != {}) {
        enable = true;
        inherit (lib.head (lib.attrValues meshFarms)) spiffe;
      };
      # Envoy refuses a pattern that compiles to more than a hundred
      # instructions, as that of several builders' names does: this takes
      # a few thousand characters of them. Only where such names are
      # matched, as the limit is that of the whole gateway.
      layered_runtime.layers = lib.mkIf (lib.any (farm: farm.listeners != {} || farm.tunnel.port != null) (lib.attrValues farms)) [
        {
          name = "nix-grpc-gateway";
          static_layer."re2.max_program_size.error_level" = 5000;
        }
      ];
      resources = {
        listeners = gather "listeners";
        routes = gather "routes";
        clusters = gather "clusters";
        secrets = gather "secrets";
      };
      static_resources.clusters = gather "staticClusters";
      bootstrap_extensions = lib.mkIf (tunnelFarms != {}) [
        {
          name = "envoy.bootstrap.reverse_tunnel.upstream_socket_interface";
          typed_config =
            typed "envoy.extensions.bootstrap.reverse_tunnel.upstream_socket_interface.v3.UpstreamReverseConnectionSocketInterface"
            // {stat_prefix = "upstream_reverse_connection";};
        }
      ];
      args = lib.mkIf (tunnelFarms != {}) ["--concurrency" (toString (lib.head (lib.attrValues tunnelFarms)).tunnel.threads)];
    };
  };
}
