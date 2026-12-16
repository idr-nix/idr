# The Envoy cluster of the gateways, for local clients and ingress gateways.
{
  id,
  port,
  name ? "${id}-postgresql",
  # The port of Patroni's API, which tells the primary; null with YugabyteDB,
  # where every node takes writes.
  patroniPort,
}: let
  hostname = "${id}.mesh";
  pg = patroniPort != null;
in
  {
    inherit name;
    type = "STRICT_DNS";
    dns_lookup_family = "V6_ONLY";
    connect_timeout = "5s";
    load_assignment = {
      cluster_name = name;
      endpoints = [
        {
          lb_endpoints = [
            {
              endpoint =
                {
                  address.socket_address = {
                    address = hostname;
                    port_value = port;
                  };
                }
                // (
                  if pg
                  then {health_check_config.port_value = patroniPort;}
                  else {}
                );
            }
          ];
        }
      ];
    };
    transport_socket = {
      name = "envoy.transport_sockets.tls";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext";
        sni = hostname;
        common_tls_context.validation_context = {
          trusted_ca.filename = "/run/idr-mesh/trust/${id}/ca.pem";
          match_typed_subject_alt_names = [
            {
              san_type = "DNS";
              matcher.exact = hostname;
            }
          ];
        };
      };
    };
  }
  // (
    if pg
    then {
      # A former primary's sessions end; while no member is the
      # primary, none starts.
      close_connections_on_host_health_failure = true;
      common_lb_config.healthy_panic_threshold.value = 0;
      # Patroni's HTTP health check uses a separate plaintext port.
      health_checks = [
        {
          timeout = "2s";
          interval = "2s";
          # Even the first connection after a quiet period needs the current primary.
          no_traffic_interval = "2s";
          unhealthy_threshold = 2;
          healthy_threshold = 1;
          http_health_check.path = "/primary";
          transport_socket_match_criteria.patroni = true;
        }
      ];
      transport_socket_matches = [
        {
          name = "patroni";
          match.patroni = true;
          transport_socket = {
            name = "envoy.transport_sockets.raw_buffer";
            typed_config."@type" = "type.googleapis.com/envoy.extensions.transport_sockets.raw_buffer.v3.RawBuffer";
          };
        }
      ];
    }
    else {}
  )
