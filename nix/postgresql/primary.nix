# The same primary for local clients and ingress gateways.
{
  id,
  port,
  replicaLag ? null,
  ...
}: let
  cluster =
    "${id}-postgresql"
    + (
      if replicaLag == null
      then ""
      else "-replicas"
    );
in {
  name = cluster;
  type = "STRICT_DNS";
  dns_lookup_family = "V6_ONLY";
  connect_timeout = "5s";
  # A former primary's sessions end; while no member is the
  # primary, none starts.
  close_connections_on_host_health_failure = true;
  common_lb_config.healthy_panic_threshold.value = 0;
  health_checks = [
    {
      timeout = "2s";
      interval = "2s";
      # Without it, Envoy checks a member again only after a minute until its
      # first connection, which a failed first check of the primary prevents.
      no_traffic_interval = "2s";
      unhealthy_threshold = 2;
      healthy_threshold = 1;
      http_health_check.path =
        if replicaLag == null
        then "/primary"
        else "/replica?lag=${replicaLag}";
    }
  ];
  load_assignment = {
    cluster_name = cluster;
    endpoints = [
      {
        lb_endpoints = [
          {
            endpoint = {
              address.socket_address = {
                address = "${id}.mesh";
                port_value = port;
              };
              health_check_config.port_value = import ./api-port.nix;
            };
          }
        ];
      }
    ];
  };
}
