{
  pkgs,
  lib,
  metricsPort,
  hardening,
}: let
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  socket = address: port_value: {socket_address = {inherit address port_value;};};
  resolver = {
    name = "envoy.network.dns_resolver.getaddrinfo";
    typed_config = typed "network.dns_resolver.getaddrinfo.v3.GetAddrInfoDnsResolverConfig";
  };
  upgrade.upgrade_type = "CONNECT";
  # The API sends Host: 127.0.0.1. Envoy uses the CONNECT request target
  # for :authority and the forward proxy dials that same authority.
  tunnel = cluster: regex: tunnelTo cluster {safe_regex = {inherit regex;};};
  tunnelTo = cluster: matcher: {
    match = {
      connect_matcher = {};
      headers = [
        {
          name = ":authority";
          string_match = matcher;
        }
      ];
    };
    route = {
      inherit cluster;
      timeout = "0s";
      # The default of 5 minutes ends quiet upgraded connections. A limit
      # still frees the tunnels of an API server that vanished.
      idle_timeout = "14400s";
      upgrade_configs = [(upgrade // lib.optionalAttrs (cluster != "peer") {connect_config = {};})];
    };
  };
  listener = address: filter: {
    name = "kubernetes";
    inherit address;
    filter_chains = [{filters = [filter];}];
  };
  metricsPath = "/stats/prometheus";
  serve = admin: resources: {config, ...}: let
    file = pkgs.writeText "kubernetes-api-network.json" (builtins.toJSON ({static_resources = resources;}
      // lib.optionalAttrs config.idr.telemetry.collecting {
        admin = {
          address = admin;
          allow_paths = [{exact = metricsPath;}];
        };
      }));
    binary = "${pkgs.envoy-bin}/bin/envoy";
  in {
    process.argv = [binary "--disable-hot-restart" "--concurrency" "2" "-c" file];
    systemd.service = {
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) (pkgs.runCommand "check-api-network" {} ''
        ${binary} --mode validate -c ${file} > "$out"
      '');
      serviceConfig = hardening.network {
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "2s";
      };
    };
  };
  loopback = socket "127.0.0.1" metricsPort;
  # For the source in whose network namespace metricsPort answers.
  monitor = group: rules: {config, ...}: let
    inherit (config.systemd) unitName;
    labels = extra: ''source="${unitName}"${lib.concatStrings (lib.mapAttrsToList (name: value: '',${name}="${value}"'') extra)}'';
  in {
    idr.telemetry = {
      metrics.envoy = {
        format = "prometheus";
        tcp = {
          port = metricsPort;
          path = metricsPath;
        };
      };
      alerts.${group}.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (rules {
        inherit unitName labels;
        peer = labels {envoy_cluster_name = "peer";};
      });
    };
  };
  increase = metric: labels: "sum by (machine, source) (increase(${metric}{${labels}}[5m]))";
  repeated = expr: summary: {
    inherit expr;
    for = "10m";
    annotations = {inherit summary;};
  };
  slow = labels: summary: {
    expr = "histogram_quantile(0.9, sum by (machine, source, le) (rate(envoy_cluster_upstream_cx_connect_ms_bucket{${labels}}[10m]))) > 1000";
    for = "15m";
    annotations = {inherit summary;};
  };
  # Health checks and undeclared targets get 403, which counts as neither.
  failing = metric: labels: summary: let
    requests = class: ''sum by (machine, source) (rate(${metric}{${labels},envoy_response_code_class=~"${class}"}[10m]))'';
  in {
    expr = "${requests "5"} / ${requests "[25]"} > 0.1";
    for = "15m";
    annotations = {inherit summary;};
  };
  peer = {
    id,
    port,
    name ? "peer",
    ...
  }: {
    inherit name;
    cluster_type = {
      name = "envoy.clusters.dns";
      typed_config =
        typed "clusters.dns.v3.DnsCluster"
        // {
          dns_lookup_family = "ALL";
          dns_refresh_rate = "2s";
          typed_dns_resolver_config = resolver;
        };
    };
    connect_timeout = "2s";
    load_assignment = {
      cluster_name = name;
      endpoints = [{lb_endpoints = [{endpoint.address = socket "${id}.mesh" port;}];}];
    };
  };
in {
  inherit socket tunnel;
  monitor = {
    ingress = monitor "kubernetes-api-ingress" (source: let
      total = metric: increase "envoy_cluster_upstream_cx_${metric}" source.peer;
    in {
      # With the private IPv4 network, a local proxy accepts every
      # connection and closes it when it cannot reach the API. Then no
      # connection receives anything.
      KubernetesApiUnreachable =
        repeated
        "${total "none_healthy"} + ${total "connect_attempts_exceeded"} > 0 or (${total "total"} > 0 unless ${total "rx_bytes_total"} > 0)"
        "Connections of the worker on {{ $labels.machine }} through ${source.unitName} keep failing to reach an API server.";
      KubernetesApiConnectionsLimited =
        repeated
        "${total "overflow"} > 0"
        "${source.unitName} on {{ $labels.machine }} keeps refusing connections to the API because the worker's Pods have reached their connection limit.";
      KubernetesApiConnectSlow = slow source.peer "Connecting to an API server through ${source.unitName} takes over a second on {{ $labels.machine }}.";
    });
    egress = monitor "kubernetes-api-egress" (source: {
      KubernetesCallbackGatewaysUnavailable =
        repeated
        "${increase "envoy_cluster_upstream_cx_none_healthy" source.peer} > 0"
        "The API server on {{ $labels.machine }} calls webhooks or aggregated APIs, but ${source.unitName} finds no callback gateway.";
      # Only the gateway receives health checks, which also return 403.
      KubernetesApiEgressDenied =
        repeated
        "${increase "envoy_http_downstream_rq_xx" (source.labels {
          envoy_http_conn_manager_prefix = "cluster";
          envoy_response_code_class = "4";
        })} > 0"
        "${source.unitName} on {{ $labels.machine }} keeps refusing requests from the API server. Check the ports and kubelets of the API server's idr.kubernetes-api-network.";
      KubernetesCallbacksFailing = failing "envoy_cluster_upstream_rq_xx" source.peer "Over 10% of the calls of the API server on {{ $labels.machine }} to webhooks and aggregated APIs cannot connect through ${source.unitName}.";
      KubernetesCallbackConnectSlow = slow source.peer "Connecting to a callback gateway through ${source.unitName} takes over a second on {{ $labels.machine }}.";
    });
    callbacks = monitor "kubernetes-callbacks" (source: {
      KubernetesCallbackGatewayClosed = {
        expr = "up{${source.labels {endpoint = "envoy";}}} == 0";
        for = "10m";
        annotations.summary = "The callback gateway ${source.unitName} on {{ $labels.machine }} is closed. It opens once the worker's Cilium agent is ready.";
      };
      KubernetesCallbacksFailing = failing "envoy_http_downstream_rq_xx" (source.labels {envoy_http_conn_manager_prefix = "cluster";}) "Over 10% of the API servers' connections to Services through ${source.unitName} fail on {{ $labels.machine }}.";
      KubernetesCallbackServiceConnectSlow = slow (source.labels {envoy_cluster_name = "direct";}) "Connecting to a Service through ${source.unitName} takes over a second on {{ $labels.machine }}.";
    });
  };
  ingress = max_connections: address: target:
    serve loopback {
      listeners = [
        (listener address {
          name = "envoy.filters.network.tcp_proxy";
          typed_config =
            typed "filters.network.tcp_proxy.v3.TcpProxy"
            // {
              stat_prefix = "api";
              cluster = "peer";
              max_connect_attempts = 3;
            };
        })
      ];
      clusters = [(peer target // {circuit_breakers.thresholds = [{inherit max_connections;}];})];
    };
  connect = {
    address,
    ranges,
    routes,
    admin ? loopback,
    gateway ? null,
    webhookURLs ? {},
    webhookSocket ? null,
  }: let
    cache = {
      name = "direct";
      dns_lookup_family = "ALL";
      dns_refresh_rate = "2s";
      dns_min_refresh_rate = "1s";
      typed_dns_resolver_config = resolver;
      resolved_address_filter = {
        inherit ranges;
        invert_match = true;
      };
    };
    proxy = name: address: rules: dynamic:
      (listener address {
        name = "envoy.filters.network.http_connection_manager";
        typed_config =
          typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
          // {
            stat_prefix = name;
            codec_type = "HTTP1";
            upgrade_configs = [upgrade];
            http_protocol_options.allow_absolute_url = true;
            route_config = {
              inherit name;
              virtual_hosts = [
                {
                  inherit name;
                  domains = ["*"];
                  routes =
                    rules
                    ++ [
                      {
                        match.connect_matcher = {};
                        direct_response.status = 403;
                      }
                      {
                        match.prefix = "/";
                        direct_response.status = 403;
                      }
                    ];
                }
              ];
            };
            http_filters =
              lib.optional dynamic
              {
                name = "envoy.filters.http.dynamic_forward_proxy";
                typed_config = typed "filters.http.dynamic_forward_proxy.v3.FilterConfig" // {dns_cache_config = cache;};
              }
              ++ [
                {
                  name = "envoy.filters.http.router";
                  typed_config = typed "filters.http.router.v3.Router";
                }
              ];
          };
      })
      // {inherit name;};
    # A CONNECT to a URL is an opaque TCP tunnel to a fixed mesh
    # destination. No part of the request becomes a DNS lookup.
    hooks =
      lib.mapAttrsToList (authority: target: let
        name = "hook-${builtins.substring 0 16 (builtins.hashString "sha256" authority)}";
      in {
        cluster = peer (target // {inherit name;});
        route = tunnelTo name {exact = authority;};
      })
      webhookURLs;
  in
    serve admin {
      listeners =
        [(proxy "cluster" address routes true)]
        ++ lib.optional (hooks != []) (proxy "webhooks" {pipe.path = webhookSocket;} (map (hook: hook.route) hooks) false);
      clusters =
        [
          {
            name = "direct";
            connect_timeout = "3s";
            lb_policy = "CLUSTER_PROVIDED";
            cluster_type = {
              name = "envoy.clusters.dynamic_forward_proxy";
              typed_config = typed "clusters.dynamic_forward_proxy.v3.ClusterConfig" // {dns_cache_config = cache;};
            };
          }
        ]
        ++ map (hook: hook.cluster) hooks
        ++ lib.optional (gateway != null) (peer gateway
          // {
            common_lb_config.healthy_panic_threshold.value = 0;
            health_checks = [
              {
                timeout = "1s";
                interval = "2s";
                no_traffic_interval = "2s";
                unhealthy_threshold = 1;
                healthy_threshold = 1;
                http_health_check = {
                  path = "/";
                  expected_statuses = [
                    {
                      start = 403;
                      end = 404;
                    }
                  ];
                };
              }
            ];
          });
    };
}
