# One local Envoy enforces all pulls. Its only upstream addresses are the
# private sockets of the namespace proxies, including for HTTPS.
{plan}: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (plan) gateway collectorNamespace pullLegs;
  namespaceUnit = config.idr.telemetry.namespaces.${collectorNamespace}.unit;
  runtime = "/run/${gateway}";
  type = name: {"@type" = "type.googleapis.com/envoy.${name}";};
  # Alloy's default pyroscope.scrape profiles, with one second of its 15 s
  # interval left for transfer. Route path matching alone ignores the query.
  profilePaths = map (profile: "/debug/pprof/${profile}") ["allocs" "block" "goroutine" "mutex" "profile?seconds=14"];
  resources = validate: leg: let
    inherit (lib.head leg.requests) tls;
    host =
      if tls != null
      then tls.serverName
      else if lib.hasInfix ":" leg.address
      then "[${leg.address}]:${toString leg.port}"
      else leg.destination;
    paths = lib.unique (lib.concatMap (request:
      if request.kind == "profiles"
      then profilePaths
      else [request.path])
    leg.requests);
    route = path: {
      match = {
        prefix = "/";
        headers = [
          {
            name = ":method";
            string_match.exact = "GET";
          }
          {
            name = ":path";
            string_match.exact = path;
          }
          {
            name = "content-length";
            present_match = false;
          }
          {
            name = "transfer-encoding";
            present_match = false;
          }
        ];
      };
      route = {
        cluster = leg.name;
        host_rewrite_literal = host;
        timeout = "30s";
      };
    };
    # Remove caller headers after route matching, so body framing is still
    # visible to the match. Keep the pseudo headers for the HTTP codec.
    upstreamFilters = [
      {
        name = "envoy.filters.http.header_mutation";
        typed_config =
          type "extensions.filters.http.header_mutation.v3.HeaderMutation"
          // {
            mutations.request_mutations = [{remove_on_match.key_matcher.safe_regex.regex = "[^:].*";}];
          };
      }
      {
        name = "envoy.filters.http.upstream_codec";
        typed_config = type "extensions.filters.http.upstream_codec.v3.UpstreamCodec";
      }
    ];
    tlsSocket = {
      name = "envoy.transport_sockets.tls";
      typed_config =
        type "extensions.transport_sockets.tls.v3.UpstreamTlsContext"
        // {
          sni = tls.serverName;
          auto_sni_san_validation = true;
          common_tls_context.validation_context.trusted_ca.filename =
            if tls.caFile == null
            then "${config.environment.etc."ssl/certs/ca-certificates.crt".source}"
            else "${tls.caFile}";
        };
    };
  in {
    cluster =
      {
        inherit (leg) name;
        connect_timeout = "3s";
        load_assignment = {
          cluster_name = leg.name;
          endpoints = [{lb_endpoints = [{endpoint.address.pipe.path = leg.socketPath;}];}];
        };
        typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
          type "extensions.upstreams.http.v3.HttpProtocolOptions"
          // {
            explicit_http_config.http_protocol_options = {};
            http_filters = upstreamFilters;
          };
      }
      // lib.optionalAttrs (tls != null) {transport_socket = tlsSocket;};
    listener = {
      name = lib.head leg.listen;
      address.socket_address = {
        address = plan.pullAddress leg.source;
        port_value = leg.port;
      };
      filter_chains = [
        {
          filters = [
            {
              name = "envoy.filters.network.http_connection_manager";
              typed_config =
                type "extensions.filters.network.http_connection_manager.v3.HttpConnectionManager"
                // {
                  stat_prefix = leg.name;
                  codec_type = "HTTP1";
                  http_protocol_options.allow_absolute_url = false;
                  normalize_path = false;
                  request_headers_timeout = "5s";
                  route_config = {
                    # Validate the whole graph at build time. The filesystem
                    # watch can deliver a new listener before its cluster.
                    validate_clusters = validate;
                    response_headers_to_remove = ["location"];
                    virtual_hosts = [
                      {
                        name = leg.name;
                        domains = ["*"];
                        routes =
                          map route paths
                          ++ [
                            {
                              match.prefix = "/";
                              direct_response.status = 403;
                            }
                          ];
                      }
                    ];
                  };
                  http_filters = [
                    {
                      name = "envoy.filters.http.router";
                      typed_config = type "extensions.filters.http.router.v3.Router" // {suppress_envoy_headers = true;};
                    }
                  ];
                };
            }
          ];
        }
      ];
    };
  };
  clusters = map (leg: (resources true leg).cluster) pullLegs;
  listeners = validate: map (leg: (resources validate leg).listener) pullLegs;
  response = kind: entries:
    pkgs.writeText "${kind}.json" (builtins.toJSON {
      resources = map (entry: type "config.${kind}" // entry) entries;
    });
  validation = pkgs.writeText "scrape-validation.json" (builtins.toJSON {
    static_resources = {
      inherit clusters;
      listeners = listeners true;
    };
  });
  generation = pkgs.runCommand "telemetry-scrapes" {} ''
    ${lib.getExe' pkgs.buildPackages.envoy-bin "envoy"} --mode validate --disable-hot-restart --concurrency 1 -c ${validation}
    mkdir "$out"
    ln -s ${response "cluster.v3.Cluster" clusters} "$out/clusters.json"
    ln -s ${response "listener.v3.Listener" (listeners false)} "$out/listeners.json"
  '';
  source = name: {
    resource_api_version = "V3";
    path_config_source = {
      path = "${runtime}/current/${name}.json";
      watched_directory.path = runtime;
    };
  };
  bootstrap = pkgs.writeText "telemetry-envoy.json" (builtins.toJSON {
    node = {
      id = gateway;
      cluster = gateway;
    };
    dynamic_resources = {
      cds_config = source "clusters";
      lds_config = source "listeners";
    };
  });
  # Rename one link under Envoy's watch for both discovery subscriptions.
  install = "${lib.getExe' pkgs.coreutils "ln"} -sfnT /etc/${gateway} ${runtime}/current";
in {
  config = lib.mkIf (pullLegs != [] && collectorNamespace != null) {
    users.groups.idr-telemetry-pulls = {};
    environment.etc.${gateway}.source = generation;
    systemd.services.${gateway} = {
      description = "Telemetry scrape gateway";
      wantedBy = ["multi-user.target" namespaceUnit];
      after = [namespaceUnit];
      partOf = [namespaceUnit];
      unitConfig.ConditionPathExists = collectorNamespace;
      reloadTriggers = [generation];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        SupplementaryGroups = ["idr-telemetry-pulls"];
        RuntimeDirectory = gateway;
        RuntimeDirectoryMode = "0700";
        NetworkNamespacePath = collectorNamespace;
        ExecStartPre = install;
        ExecReload = install;
        ExecStart = "${lib.getExe' pkgs.envoy-bin "envoy"} --disable-hot-restart --concurrency 1 --drain-time-s 1 -c ${bootstrap}";
        Restart = "always";
        RestartSec = "2s";
        CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        NoNewPrivileges = true;
        ProtectHome = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
      };
    };
  };
}
