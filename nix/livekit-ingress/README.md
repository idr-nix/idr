## LiveKit Ingress

[Ingress](https://docs.livekit.io/transport/self-hosting/ingress/) publishes
RTMP, WHIP and URL inputs into [LiveKit](../livekit/README.md) rooms.
Applications create and manage ingresses through the LiveKit API. RTMP and
WHIP endpoints have reusable stream keys. Creating a URL input starts a new
job each time.

### Workers

Declare `ingest` as a client of LiveKit and of the same Redis service the
server uses. Give both clients the mesh ID of this role. Here
[Valkey](../valkey/README.md#replicas-and-failover) runs Sentinel.

```nix
# nix/role/ingest/nixos-module.nix
top: {config, lib, ...}: let
  inherit (lib.importJSON ./meta.json) id;
  role = "ingest-${id}";
  media = top.self.nixosConfigurations.media-1.config.system.services.media;
  database = top.self.nixosConfigurations.db1.config.system.services.database;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${role}.enable = lib.mkEnableOption "LiveKit Ingress";
  config = lib.mkIf config.idr.roles.${role}.enable {
    system.services.ingest = {config, ...}: let
      lk = config.idr.livekit-client.ingest;
      db = config.idr.valkey-client.ingest;
    in {
      imports = [
        top.inputs.idr.modules.service.livekit-ingress
        top.inputs.idr.modules.service.envoy-gateways
        media.idr.livekit.clients.ingest.module
        database.idr.valkey.clients.ingest.module
      ];
      idr.mesh.id = id;
      idr.livekit-ingress = {
        replicas = {
          enable = true;
          psk = {sopsFile = ./workers.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        settings = {
          api_key = lk.apiKey;
          api_secret = lk.apiSecret;
          ws_url = lk.wsUrl;
          redis = {
            sentinel_master_name = db.sentinel.primaryName;
            sentinel_addresses = ["${db.host}:${toString db.sentinel.port}"];
            username = db.user;
            password = db.password;
          };
          rtmp_port = 1935;
          whip_port = 8080;
          rtc_config.udp_port = 7885;
        };
      };
    };
  };
}
```

Enable the role on each worker machine. Use the
[upstream settings](https://github.com/livekit/ingress/blob/v1.7.0/pkg/config/config.go),
including `cpu_cost`, in `idr.livekit-ingress.settings`. Supply a
[secret](../secrets/README.md#secrets-in-module-options) for each API
secret, password or private key file. Set `rtmp_port` or `whip_port` to
`-1` to disable that listener. Zero selects its upstream default.

For one worker outside the mesh, join the [private namespace](../network/README.md)
of LiveKit and Redis. Supply the API key that LiveKit accepts and leave
`replicas.enable` off. WHIP advertises the namespace's IPv6 address by
default.

```nix
# In the role with LiveKit and Redis in the media namespace
system.services.ingest = {
  imports = [top.inputs.idr.modules.service.livekit-ingress];
  idr.network.join = "media";
  idr.livekit-ingress.settings = {
    api_key = "ingest";
    api_secret = {sopsFile = ./media.enc.json; key = "ingest";};
    ws_url = "ws://127.0.0.1:7880";
    redis.address = "127.0.0.1:6379";
  };
};
```

### Publishing through Envoy

Set the public URL prefixes on the **LiveKit server** before creating
endpoints. Use the stream key and URL returned by `CreateIngress` in the
encoder. Keep stream keys, signed URLs, authorization and WHIP `Location`
headers out of logs and traces. WHIP paths can contain a stream key.

```nix
# In the media role
system.services.media.idr.livekit.settings.ingress = {
  rtmp_base_url = "rtmps://publish.example.com:1936/live";
  whip_base_url = "https://publish.example.com/whip";
};
```

Give an [Envoy gateway](../envoy/README.md#gateways) the following
listeners and routes. The example uses its HTTPS route table, a
[certificate](../idr/certs/README.md) named `publish` and a separate
RTMPS listener. Import `ingest.idr.envoy.gateways.public.module` on the
gateway and publish TCP port 1936 there alongside HTTPS.

```nix
# In the ingest role, alongside the worker settings
system.services.ingest = {config, ...}: let
  public = config.idr.envoy.gateways.public;
  cfg = config.idr.livekit-ingress.settings;
  peer = config.idr.mesh.id;
  whip = {inherit peer; port = cfg.whip_port;};
  check = path: {
    timeout = "2s";
    interval = "5s";
    no_traffic_interval = "5s";
    unhealthy_threshold = 1;
    healthy_threshold = 1;
    http_health_check = {inherit path;};
  };
  certificate = top.config.idr.secrets.publish.certificate;
in {
  idr.secrets.public-psk = {sopsFile = ./public.enc.json; key = "psk"; generate.wireguard.psk = true;};
  idr.mesh.peers.${public.id}.inbound = {
    rtmp = {proto = "tcp"; port = cfg.rtmp_port;};
    whip = {proto = "tcp"; port = cfg.whip_port;};
    availability = {proto = "tcp"; port = cfg.health_port;};
  };
  idr.envoy.gateways.public = {
    id = "bbbbbbbbbbbb"; # Public gateway mesh ID.
    psk = top.idr-lib.secretSourceOf config.idr.secrets.public-psk;
    ingress.certificates = [certificate];
    ingress.envoy = {
      meshClusters = {whip-start = whip; whip-control = whip;};
      resources = {
        routes = [{
          name = public.ingress.routes;
          virtual_hosts = [{
            name = "whip";
            domains = ["publish.example.com"];
            routes = [
              {
                match = {
                  path_separated_prefix = "/whip";
                  headers = [{name = ":method"; string_match.exact = "POST";}];
                };
                route.cluster = "whip-start";
              }
              {match.path_separated_prefix = "/whip"; route.cluster = "whip-control";}
            ];
          }];
        }];
        clusters = [
          {name = "whip-start"; health_checks = [(check "/availability")];}
          {name = "whip-control"; health_checks = [(check "/health")];}
          {
            name = "rtmp";
            type = "STRICT_DNS";
            dns_lookup_family = "V6_ONLY";
            common_lb_config.healthy_panic_threshold.value = 0;
            health_checks = [(check "/availability")];
            load_assignment = {
              cluster_name = "rtmp";
              endpoints = [{
                lb_endpoints = [{
                  endpoint = {
                    address.socket_address = {address = "${peer}.mesh"; port_value = cfg.rtmp_port;};
                    health_check_config.port_value = cfg.health_port;
                  };
                }];
              }];
            };
          }
        ];
        listeners = [{
          name = "rtmps";
          address.socket_address = {address = "::"; ipv4_compat = true; port_value = 1936;};
          filter_chains = [{
            transport_socket = {
              name = "envoy.transport_sockets.tls";
              typed_config = {
                "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                common_tls_context.tls_certificate_sds_secret_configs = [{inherit (certificate) name;}];
              };
            };
            filters = [{
              name = "envoy.filters.network.tcp_proxy";
              typed_config = {
                "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                stat_prefix = "rtmp";
                cluster = "rtmp";
              };
            }];
          }];
        }];
      };
    };
  };
};
```

The gateway checks `/availability` for new publications. Ingress checks
capacity against the highest job cost. Version 1.7.0 treats omitted CPU
costs as zero. Set `rtmp_cpu_cost`, `whip_cpu_cost`,
`whip_bypass_transcoding_cpu_cost` and `url_cpu_cost` under
`settings.cpu_cost` to match your streams.

WHIP session requests such as `DELETE` can still reach a busy worker. Any replica can
route them over Redis. Preserve the path, `Location`, `ETag`, `If-Match`,
`Link` and `Authorization` headers. Keep the worker's health, metrics,
debug and internal relay endpoints private.

After a successful `DELETE` of a transcoded WHIP session, Ingress 1.7.0
can report `ENDPOINT_ERROR` with `room disconnected` as it leaves the
room. Confirm the publisher has left before reusing the stream key.

### WHIP media

With WHIP passthrough, the publisher sends media directly to the
[LiveKit room server](../livekit/README.md#signaling-and-media).
Encoders that use the ICE servers in the `Link` headers can use that
server's TURN configuration.

With transcoding, media goes to the selected Ingress worker. On the mesh IDR advertises
the worker's mesh address and UDP port 7885 by default. Allow that port to
mesh publishers or to a [coturn mesh relay](../coturn/README.md#configure-a-gateway)
with the Ingress service in `relayTo`. Configure TURN on the encoder for
this mode. For public publishers without TURN, each worker needs a direct
ICE mapping to its own media socket. Set `rtc_config.node_ip` and publish
the corresponding UDP port on that worker. The HTTPS gateway carries only
signaling and cannot select the session's UDP socket.

### URL imports

LiveKit can assign a URL job to any worker. Give all replicas the same
[forward proxy grant](../envoy/README.md#forward-proxy-for-runtime-destinations)
for HTTP and HTTPS. Include the destinations of redirects, HLS playlists
and segments. The proxy authenticates by mesh address, since Ingress
requires a proxy URL without credentials.

```nix
# In the ingest role
system.services.ingest = {config, ...}: {
  idr.secrets.sources-psk = {sopsFile = ./sources.enc.json; key = "psk"; generate.wireguard.psk = true;};
  idr.envoy.gateways.sources = {
    id = "cccccccccccc"; # Source gateway mesh ID.
    psk = top.idr-lib.secretSourceOf config.idr.secrets.sources-psk;
    egress.listeners = [];
    egress.forwardProxy = {
      hostnames = ["media.example.com" "cdn.example.com"];
      tls = false;
    };
  };
  idr.livekit-ingress.settings.url_pull_proxy =
    config.idr.envoy.gateways.sources.egress.forwardProxy.url;
};
```

Enable `idr.forwardProxy` on the gateway and import
`ingest.idr.envoy.gateways.sources.module` there. Here the worker verifies
TLS directly with the origin. Add `allowHttp = true;` to the grant for
plain HTTP on port 80.

Ingress 1.7.0 drops samples while it joins the room and publishes each
track. A short HLS recording from a fast origin can finish before any
media reaches subscribers. Pace prerecorded streams at the origin. If
the first frames matter, use a real-time publisher with a lead-in and
wait for the receiver to confirm media before starting the content.

SRT uses UDP and needs a separately permitted route. To pull from private
SRT sources set `block_internal_srt_pull = false` for workers trusted with
those destinations. UDP input binds a local port chosen by the request.
Enable it only for trusted callers with `enable_udp_url_pull = true` both
in the worker settings and in the LiveKit server's `settings.ingress`.

### Operation

For HA run at least two workers on separate machines. With `replicas.enable`,
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
withdraw one worker at a time and let its streams finish. Deployment
continues in the background after ten seconds of draining. A continuous
stream can hold a restart indefinitely. Set `systemd.service.serviceConfig.TimeoutStopSec`
to bound that wait and terminate remaining streams at the deadline.
Allow time for draining when choosing [API key retention](../livekit/README.md#key-rotation).

After a worker failure, reconnect encoders with their existing stream keys
and start another URL job for each interrupted import. With
[monitoring](../telemetry/README.md), the LiveKit Ingress dashboard shows
sessions, capacity, publication outcomes, latency and deployments.
