{
  id,
  port,
  pg,
}: let
  hostname = "${id}.mesh";
  cluster = import ../postgresql/primary.nix {inherit id port;};
in
  (
    if pg
    then cluster
    else {
      inherit (cluster) type name dns_lookup_family connect_timeout;
      load_assignment = {
        cluster_name = cluster.name;
        endpoints = [
          {
            lb_endpoints = [
              {
                endpoint.address.socket_address = {
                  address = hostname;
                  port_value = port;
                };
              }
            ];
          }
        ];
      };
    }
  )
  // {
    # Patroni's HTTP health check uses a separate plaintext port.
    health_checks =
      if !pg
      then []
      else
        map (check:
          check
          // {
            transport_socket_match_criteria.patroni = true;
            # Even the first connection after a quiet period needs the current primary.
            no_traffic_interval = check.interval;
          })
        cluster.health_checks;
    transport_socket_matches =
      if !pg
      then []
      else [
        {
          name = "patroni";
          match.patroni = true;
          transport_socket = {
            name = "envoy.transport_sockets.raw_buffer";
            typed_config."@type" = "type.googleapis.com/envoy.extensions.transport_sockets.raw_buffer.v3.RawBuffer";
          };
        }
      ];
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
