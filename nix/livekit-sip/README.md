## LiveKit SIP

[LiveKit SIP](https://docs.livekit.io/transport/self-hosting/sip-server/)
connects calls to [LiveKit](../livekit/README.md) rooms. Use the
[SIP gateway](../sip/README.md) to reach carriers and phones. The bridge
in this example talks to the gateway, room servers and Redis over the mesh.

### A bridge

Declare `telephony` as a client of both LiveKit and its Redis service.
Give both clients the mesh ID of the `voice` service, which its role
declares in its [metadata](../../docs/mk-role.md#role-metadata). Here
[Valkey](../valkey/README.md#replicas-and-failover) runs Sentinel.

```nix
# nix/role/voice/flake-module.nix
idr.meta.roles.voice.voiceId = "7c7c7c7c7c7c";
```

```nix
# nix/role/voice/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.voice;
  cfg = config.idr.roles.${meta.name};
  media = top.self.nixosConfigurations.media-1.config.system.services."media-${top.self.idr.meta.roles.media.id}";
  database = top.self.nixosConfigurations.db1.config.system.services."database-${top.self.idr.meta.roles.database.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the voice bridge";
  config = lib.mkIf cfg.enable {
    system.services."voice-${meta.id}" = {config, ...}: let
      lk = config.idr.livekit-client.telephony;
      db = config.idr.valkey-client.telephony;
      sip = config.idr.sip;
    in {
      imports = [
        top.inputs.idr.modules.service.livekit-sip
        top.inputs.idr.modules.service.sip
        media.idr.livekit.clients.telephony.module
        database.idr.valkey.clients.telephony.module
      ];
      idr.mesh.id = meta.voiceId;
      idr.livekit-sip = {
        replicas = {
          enable = true;
          psk = {sopsFile = ./bridges.enc.json; key = "psk"; generate.wireguard.psk = true;};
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
          sip_port = sip.port;
          rtp_port = "${toString sip.mediaPorts.from}-${toString sip.mediaPorts.to}";
          use_external_ip = false;
          health_port = 8080;
        };
      };
      idr.sip = {
        mediaPorts = {from = 10000; to = 20000;};
        health.port = config.idr.livekit-sip.settings.health_port;
        authentication = {
          username = "gateway";
          password = {sopsFile = ./gateway.enc.json; key = "password"; generate.password = {}; rotate = null;};
        };
        gateways.main = {
          id = top.self.idr.meta.roles.gateway.gatewayId;
          psk = {sopsFile = ./peer.enc.json; key = "psk"; generate.wireguard.psk = true;};
          trunks.provider = {
            host = "sip.provider.example";
            numbers = ["+4930123456"];
            sources = ["203.0.113.0/24"];
          };
        };
      };
    };
  };
}
```

Set `idr.roles.${top.self.idr.meta.roles.voice.name}.enable = true;` on each
bridge machine. In the gateway service import the voice service's
`idr.sip.gateways.main.module`. The gateway authenticates to the bridge as
`gateway`. Keep carrier credentials in
`idr.sip.gateways.main.trunks.provider.authentication`.

Configure LiveKit's inbound trunk with the number and gateway credentials,
and a dispatch rule selecting the room for each incoming call. Use the
gateway trunk's `domain` (by default its `host`) as the LiveKit outbound
trunk's address. In this example the mesh resolves `sip.provider.example`
to the gateway. Declare these once per cluster in
[LiveKit SIP resources](../livekit-sip-resources/README.md) or create them through
[LiveKit's SIP API](https://docs.livekit.io/reference/telephony/sip-api/).

### Settings

Use [upstream settings](https://github.com/livekit/sip/blob/v1.30.0/pkg/config/config.go)
in `idr.livekit-sip.settings`. Supply a
[secret](../secrets/README.md#secrets-in-module-options) for passwords,
API secrets and private key files. Keep `cluster_id` empty with a self-hosted
LiveKit server. All bridges for that server need access to the same Redis
service. For a single Redis endpoint, replace the two Sentinel settings
with `address = "${db.host}:${toString db.port}";`.

On the mesh the bridge uses an IPv4 placeholder for address discovery by default.
The gateway takes its actual mesh address from the SIP messages.
Keep the SIP and RTP ports in agreement with the application's settings.
The gateway uses the HTTP health check to avoid sending calls to a
draining or overloaded bridge.

### A single bridge outside the mesh

For a local bridge, place LiveKit, Redis and the bridge in the same
[private namespace](../network/README.md#place-a-service). Omit the mesh
ID, or set `idr.mesh.enable = false` to keep an ID. The bridge requests
an IPv4 address for SIP discovery in that namespace.

```nix
# In the voice role, with LiveKit and Redis listening on loopback in its voice namespace.
idr.network.namespaces."voice-${meta.id}" = {};
system.services."bridge-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.livekit-sip];
  idr.network.join = "voice-${meta.id}";
  idr.livekit-sip.settings = {
    api_key = "telephony";
    api_secret = {sopsFile = ./voice.enc.json; key = "telephony";};
    ws_url = "ws://127.0.0.1:7880";
    redis.address = "127.0.0.1:6379";
  };
};
```

Use the same API key and secret on LiveKit. The local bridge has no
carrier access by default.

### Operation

Run at least two replicas on different machines to keep taking new calls
during deployments. The gateway chooses an available bridge for each
inbound call. LiveKit assigns outbound calls over Redis, so every eligible
replica must reach the selected trunk. A failed bridge loses its own calls.

With `replicas.enable`, [rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
withdraw one replica at a time. It stops taking outbound assignments and
waits for its calls to finish. By default a deployment continues in the
background after ten seconds of draining. The bridge has 24 hours and
ten minutes to finish its calls before systemd stops it forcibly.
A settings change or an
[activated API key](../livekit/README.md#key-rotation) also restarts the
bridge. Allow time for all replicas to drain when choosing key retention.

With [monitoring](../telemetry/README.md), the LiveKit SIP dashboard shows
availability, calls, setup latency, media and errors. Set
`settings.prometheus_port` to change the default port of 6790. On the mesh a failed
Redis probe withdraws the bridge from new gateway calls. A healthy HTTP
response alone reports only the process's lifecycle and CPU load.
