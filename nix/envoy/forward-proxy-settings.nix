{lib}: let
  inherit (lib) mkOption types;
  object = types.attrsOf types.json;
  duration = description: example:
    mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      inherit description example;
    };
in {
  options = {
    httpConnectionManager = {
      access_log = mkOption {
        type = types.listOf object;
        default = [];
        description = ''
          Envoy access log configurations for this client's proxy traffic,
          as a list of `envoy.config.accesslog.v3.AccessLog` objects.
        '';
      };
      stream_idle_timeout = duration "How long an idle proxy stream can stay open." "120s";
      request_headers_timeout = duration "How long Envoy waits to receive the client's request headers." "10s";
    };

    cluster = {
      connect_timeout = duration "How long Envoy waits to establish an upstream connection. The proxy defaults to 5s." "3s";
      circuit_breakers = mkOption {
        type = types.nullOr object;
        default = null;
        example.thresholds = [{max_connections = 64;}];
        description = "Upstream concurrency limits for this client, as Envoy's `envoy.config.cluster.v3.CircuitBreakers` object.";
      };
    };

    dnsCache = {
      max_hosts = mkOption {
        type = types.nullOr (types.ints.between 1 4294967295);
        default = null;
        example = 256;
        description = "Maximum number of entries in this client's DNS cache.";
      };
      host_ttl = duration "How long unused hosts can remain cached before Envoy evicts them." "120s";
      dns_query_timeout = duration "How long Envoy waits for a DNS query." "3s";
      dns_cache_circuit_breaker = mkOption {
        type = types.nullOr object;
        default = null;
        example.max_pending_requests = 32;
        description = "DNS lookup concurrency limit for this client, as Envoy's `DnsCacheCircuitBreakers` object with `max_pending_requests`.";
      };
    };
  };
}
