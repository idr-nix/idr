## SIP gateways

A SIP gateway connects applications on the [service mesh](../mesh/README.md)
to SIP trunks and phones on public or private networks. The gateway runs Kamailio for SIP
signaling and rtpengine for media relay in a single mesh workload.
The application and the phone or trunk can use different SIP transports,
media encryption settings and IP versions. When needed, rtpengine can
transcode supported audio codecs, convert between DTMF events and in-band
tones, and bridge T.38 and audio fax.

In the application’s service configuration, import `inputs.idr.modules.service.sip`.
Give each SIP gateway a name under `idr.sip.gateways`. In each entry,
set the mesh ID and PSK of the gateway service and list its trunks and client groups.
The roles declare their services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/voice/flake-module.nix
idr.meta.roles.voice.voiceId = "aaaaaaaaaaaa";

# nix/role/gateway/flake-module.nix
idr.meta.roles.gateway.gatewayId = "bbbbbbbbbbbb";
```

```nix
# nix/role/voice/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.voice;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."voice-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.sip];
      idr.mesh.id = meta.voiceId;
      idr.sip.transport = "tcp";
      idr.sip.mediaPorts = {from = 10000; to = 20000;};

      idr.sip.gateways.main = {
        id = top.self.idr.meta.roles.gateway.gatewayId;
        psk = {sopsFile = ./gateway-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        trunks.provider = {
          host = "sip.provider.example";
          numbers = ["+4930123456"];
          sources = ["203.0.113.0/27"];
          authentication = {
            username = "account";
            password = {sopsFile = ./provider.enc.json; key = "password";};
          };
        };
        clients.office = {
          domain = "sip.example.com";
          sources = ["198.51.100.0/24"];
        };
      };
    };
  };
}
```

For each application the gateway serves, import that application’s
`idr.sip.gateways.<name>.module` into the gateway service. Here, `voice` declares
this gateway as `main`, so the gateway imports `voice`’s `idr.sip.gateways.main.module`.

```nix
# nix/role/gateway/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.gateway;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."gateway-${meta.id}" = {
      imports = [
        top.self.nixosConfigurations.voice-1.config.system.services."voice-${top.self.idr.meta.roles.voice.id}".idr.sip.gateways.main.module
      ];
      idr.mesh.id = meta.gatewayId;
      idr.dataDirs.default.path = "/persist/sip-gateway-${meta.id}";
    };
  };
}
```

```nix
# nix/machine/voice-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.voice.name}.enable = true;

# nix/machine/gateway-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.gateway.name}.enable = true;
```

With `idr.dataDirs.default.path` on persistent storage, the gateway can
reuse unexpired phone registrations after an orderly reboot. Phones using
TCP, TLS or WebSocket still need to reconnect. Set the path before the
gateway first starts: one that already runs uses it only after
`systemctl restart gateway-<role-id>`, and starts there without registrations.

For outbound calls, `voice` uses the provider’s usual SIP URI,
`sip:<number>@sip.provider.example`. Inside `voice`, the service mesh
resolves `sip.provider.example` to the gateway.

If `voice` places a call with `1001` as the user in its SIP `From` header, the
provider sees `sip:1001@sip.provider.example`. On a call from `voice` to an
office phone, the phone sees `sip:1001@sip.example.com`.

Configure the provider to send calls for `+4930123456` to the gateway, which
forwards them to `voice`.

For the office phones, point `sip.example.com` to the gateway in the DNS they
use. Calls from those phones to `sip:<user>@sip.example.com` then reach `voice`.

For each new inbound call, the gateway chooses the healthy `voice` instance with
the lowest ratio of active calls to [mesh weight](../mesh/README.md#workload-details).

### Applications

Except for `idr.sip.mediaPorts`, the application-wide settings below can also
be set under `idr.sip.gateways.<name>` for an individual gateway. For example,
`idr.sip.gateways.main.recording = true;` enables recording for this
application’s calls through `main`. If a gateway
overrides `transport` and no port is set explicitly, the port follows that
gateway’s transport.

| Option | Purpose |
|---|---|
| `idr.sip.port`, `idr.sip.transport` | Port and transport the gateway uses to reach the application over the mesh. The transport defaults to `"udp"`. The port defaults to `5060` for `"udp"` or `"tcp"` and `5061` for `"tls"`. |
| `idr.sip.mediaPorts` | Required UDP port range on which the application receives media from its gateways. |
| `idr.sip.addresses` | Where the gateway sends media to the application. `"announced"` (default) uses the addresses the application advertises in SDP. Use `"source"` if those addresses are unreachable over the mesh. It uses the source IP of the application’s SIP messages and is the default when `idr.mesh.ipv4Placeholder = true`. |
| `idr.sip.mediaEncryption`, `idr.sip.codecs`, `idr.sip.t38` | Between the application and the gateway, audio defaults to plain RTP over the WireGuard mesh. The codec list is unrestricted by default, and T.38 fax is disabled. Each trunk or client group configures media encryption separately. |
| `idr.sip.authentication` | Credentials the gateway uses to answer SIP Digest challenges from the application. By default, the gateway forwards authentication challenges to the caller. For phones authenticating to the gateway, see [Clients](#clients). |
| `idr.sip.health` | By default, the gateway checks each application instance with SIP `OPTIONS`. To use HTTP, set `idr.sip.health = { port = 8080; path = "/health"; };`. An HTTP `200` marks the instance ready to receive calls. With `idr.mesh.rolling.enable`, this endpoint is also the application’s default [mesh health check](../mesh/README.md#health-checks-and-rolling-restarts), named `sip` and probed at the instance’s own mesh address. |
| `idr.sip.pings` | By default, the gateway sends SIP `OPTIONS` to the application during an active call. Set to `false` if the application ignores these requests or replies `481` even while the call is active. |
| `idr.sip.maxCalls` | Each gateway instance limits concurrent calls for the application. It counts inbound and outbound calls across all application instances, trunks and client groups. At the limit, it rejects new calls with `503`. Calls to configured emergency numbers still go through and count toward the limit. The default is `null` (unlimited). |
| `idr.sip.recording` | Set to `true` to [record audio](#records) for the application’s calls. The default is `false`. A trunk can still enable recording for its own calls. |
| `idr.sip.gateways.<name>.id`, `idr.sip.gateways.<name>.psk` | Set `id` to the gateway service’s `idr.mesh.id`. Set `psk` to a [secret source](../secrets/README.md#secrets-in-module-options) for the WireGuard preshared key that both services use. |
| `idr.sip.gateways.<name>.trunks.<trunk>`, `idr.sip.gateways.<name>.clients.<group>` | Define the [SIP trunks](#trunks) and [client groups](#clients) that connect to the application through this gateway. |
| `idr.sip.gateways.<name>.module` | Import this generated module into the gateway service. It adds the application as a mesh peer and configures the gateway to serve the application’s trunks and client groups. |

The gateway rejects application SDP that uses ICE. With `"announced"`, media
addresses must also belong to the application’s mesh network. If an
application sends an offer that violates either rule in a SIP request, the
gateway replies `488 Not Acceptable Here`.

### Trunks

Each declared trunk is enabled by default. To disable an imported trunk,
set `idr.sip.gateways.main.trunks.provider.enable = false;`.

By default, `sources = "auto"` uses the IP addresses of `host` and, when
`port = null`, its DNS SRV targets. The gateway checks the source even for
calls to a registered contact.

If the provider sends in-dialog requests such as `BYE` or a re-INVITE from
other addresses, list all its signaling addresses or networks in `sources`.
The list replaces the automatic addresses. This applies even to outbound-only
trunks.

| Option | Purpose |
|---|---|
| `host` | Hostname or IP address of the provider’s SIP server. |
| `transport` | SIP transport between the gateway and the provider. Defaults to `"udp"` and also accepts `"tcp"` or `"tls"`. With `"tls"`, the gateway verifies the provider’s certificate against `host` on outbound connections and requires TLS for inbound calls from this provider. |
| `port` | Defaults to `5060` for UDP or TCP and `5061` for TLS. Set to `null` to discover the provider’s servers and ports through DNS SRV records. If a server gives no reply or returns `503`, the gateway tries the next available target. |
| `domain` | Domain the application dials in `sip:<number>@<domain>` to send a call through this trunk. Defaults to `host`. Set `domain` explicitly when `host` is an IP address. |
| `direction` | Defaults to `"both"`. Set to `"inbound"` for calls from the provider to the application only, or `"outbound"` for calls from the application to the provider only. |
| `numbers` | Called numbers this trunk routes to the application. List exact numbers or prefixes ending in `*`, such as `"+4930123*"`. Among trunks matching the same inbound source, the gateway tries an exact number first, then the longest matching prefix. A trunk with `numbers = [];` (the default) receives the remaining calls from that source. |
| `outboundNumbers` | Numbers the application may dial or transfer calls to through this trunk. Use exact numbers or prefixes ending in `*`, such as `"+4930*"`. The default `[]` allows any number. Configured emergency numbers are always allowed. |
| `maxCalls` | Maximum concurrent calls through this trunk per gateway instance, counting inbound and outbound calls together. The default `null` sets no trunk limit. When either the trunk or application limit is reached, new calls receive `503`. Calls to configured emergency numbers still go through and count toward both limits. |
| `calledNumber` | SIP field the gateway reads to match an inbound call against `numbers`. The default is `"requestUri"` (Request-URI), or `"to"` (`To` header) when `registration` is configured. Use `"pCalledPartyId"` if the provider sends the number in `P-Called-Party-ID`. The application receives the selected number in the Request-URI. |
| `sources` | `"auto"` (default) or a nonempty list of IP addresses or CIDR ranges the provider may send SIP from. |
| `authentication` | By default, the gateway forwards the provider’s authentication challenges to the application. Set `username` and `password` for the gateway to answer SIP Digest challenges on outbound calls. Optionally set `realm` to restrict the credentials to that realm. |
| `registration` | If the provider requires registration for incoming calls, set `registration = {};` to register at `host` using the trunk’s `authentication` credentials. Set `registration.authentication` if the registrar requires different credentials. One gateway instance maintains the registration at a time, and another takes over if it stops. Registration is disabled by default. |
| `requestUriDomain`, `identityDomain` | The host of the Request-URI that the provider gets, and the host in `From` and `P-Asserted-Identity`. Both default to `host`, which the gateway still connects to. |
| `tlsProfile` | A [TLS client profile](#tls-profiles) of the gateway for this trunk, by its name. With the default `null`, the gateway checks the provider’s certificate for `host` against the system’s trusted CAs. |
| `fromUser` | Set this if the provider requires its account name in the `From` header of outbound calls. The gateway sends `sip:<fromUser>@<identityDomain>` in `From` and puts the application’s caller identity in `P-Asserted-Identity`. By default, the gateway keeps the user from the application’s `From` header. |
| `callerId` | Without `fromUser`, the gateway sends the caller identity in `From` (`"from"`, the default). Set `"both"` if the provider also requires `P-Asserted-Identity`. With `fromUser` set, `"pai"` is automatic and required. The gateway builds the caller URI `sip:<caller>@<identityDomain>` from the user in the application’s `From` header and discards identity headers supplied by the application. |
| `mediaEncryption` | Audio encryption between the gateway and the provider. The default `["none"]` uses plain RTP. `"sdes"` uses SRTP with keys in SDP, and `"dtls"` uses DTLS-SRTP. The gateway accepts any listed method from the provider and offers its first choice. For example, `["sdes" "none"]` offers SRTP but allows the provider to answer with plain RTP. |
| `codecs` | Audio codecs the provider accepts, listed by SDP name, for example `["PCMA" "PCMU"]`. Defaults to the application’s codec setting. The gateway passes through offered codecs that both sides accept. If the offer contains no common codec, the gateway can transcode supported formats when `idr.sip.gateway.transcoding` is enabled (the default). |
| `t38` | Set to `true` if the provider accepts T.38 fax. With the default `false`, the gateway converts a T.38 offer from the application to audio fax for the provider. The T.38 stream itself is unencrypted regardless of `mediaEncryption`. |
| `dtmf` | By default (`"rfc4733"`), the provider sends and receives keypad digits as RTP `telephone-event` events. Set `"inband"` if the provider requires tones in the audio. The gateway converts between those tones and the application’s events in both directions. This requires `idr.sip.gateway.transcoding` and a shared audio codec the gateway can transcode, such as G.711, G.722 or Opus. |
| `pings` | By default, the gateway sends SIP `OPTIONS` to the provider during an active call. Set to `false` if the provider ignores these requests or replies `481` even while the call is active. |
| `checks` | For outbound calls with `port = null`, the gateway periodically sends SIP `OPTIONS` to each DNS SRV target. Any SIP reply counts. The gateway skips targets marked down unless all are down, in which case it tries them in turn. `idr.sip.gateway.trunkChecks` sets the interval and failure threshold. Checks are enabled by default. Set to `false` if the provider asks you to avoid `OPTIONS` outside calls. |
| `recording` | Set to `true` to [record audio](#records) for calls through this trunk. With the default `false`, the gateway records these calls only if recording is enabled for the application. |

With `outboundNumbers` set to a nonempty list, the gateway returns `403` if the
application dials or transfers a call to a disallowed number, or if the `To`
header differs from the number dialed. If the application redirects an
incoming call from the provider, the gateway returns `480` to the provider.

### Clients

A client group defines how phones and softphones reach an application through
the gateway. Its `domain` is the domain in the SIP addresses those phones dial.
For example, a phone in the `office` group can dial `sip:1001@sip.example.com`.

Set `users` to the names or numbers at this domain that should route to the
application. For example, `users = ["1001" "support"];` routes calls to
`sip:1001@sip.example.com` and `sip:support@sip.example.com`. With the
default `users = [];`, the group handles any destination at this domain that
no other group lists.

Each declared client group is enabled by default. List at least one phone
address or network in `sources`. For roaming phones, set
`sources = top.idr-lib.allNetworks;` and configure authentication.
To disable an imported group, set
`idr.sip.gateways.main.clients.office.enable = false;`.

Client groups support the same `mediaEncryption`, `codecs`, `dtmf`,
`t38`, `pings` and `maxCalls` settings described under [Trunks](#trunks). On
each gateway instance, `maxCalls` limits concurrent calls across all phones in
the group.

By default, phones can use UDP, TCP or TLS if the gateway offers that transport.
Set `transports` to choose which ones the group accepts. Include `"wss"`
explicitly to allow secure WebSocket connections.

Browser calls use DTLS-SRTP for media, so each group that enables `"wss"`
must include `"dtls"` in `mediaEncryption`.

Set `origins` to the web origins that host your browser phones, for example
`["https://phone.example.com"]`. The gateway accepts WebSocket connections from
any origin listed by any of its WSS groups. If any WSS group leaves `origins`
empty (the default), the gateway accepts connections from any origin.

Define phone accounts under `authentication.users` to enable SIP Digest
authentication. For each account, set either `password` or `ha1` (the MD5
hash of `username:realm:password`). When `alice` authenticates and places a
call, the gateway sends `P-Asserted-Identity: <sip:alice@sip.example.com>` to
the application.

To let phones authenticate with an access token over TLS or WSS, set
`authentication.oidc.issuer` to your OpenID Connect issuer URL and
`authentication.oidc.audience` to the expected token audience. The gateway reads
the SIP username from the token’s `sip_identity` claim. Set
`authentication.oidc.userClaim` if your provider uses a different claim.
[RFC 8898](https://www.rfc-editor.org/rfc/rfc8898.html)

By default, phones authenticated with SIP Digest or an access token can
register with the gateway. Set `registration = false` to disable registration
for this group. Once a phone registers, the application can call it at
`sip:<user>@<domain>`. In the example below,
`authentication.users.alice.numbers = ["1001"];` lets the application reach
Alice’s phone at either `sip:alice@sip.example.com` or `sip:1001@sip.example.com`.

```nix
# nix/role/voice/nixos-module.nix, in the voice service
idr.sip.gateways.main = {
  # ...
  clients.office = {
    domain = "sip.example.com";
    sources = ["198.51.100.0/24"];
    authentication.users.alice = {
      password = {sopsFile = ./phones.enc.json; key = "alice";};
      numbers = ["1001"];
    };
  };
};
```

### The gateway

| Option | Purpose |
|---|---|
| `idr.sip.gateway.udp.port`, `idr.sip.gateway.tcp.port` | UDP and TCP signaling ports for phones and trunks. Both default to `5060`. Set either to `null` to disable it. |
| `idr.sip.gateway.privateAddresses` | Native addresses on the private carrier network, up to one per family. The default `[]` selects the public network. |
| `idr.sip.gateway.tls.certificates` | Give a list of [certificate declarations](../idr/certs/README.md#use-a-certificate) or map each certificate name to its JSON SOPS file. Adding a certificate enables SIP over TLS. |
| `idr.sip.gateway.tls.clientProfiles`, `idr.sip.gateway.tls.serverProfiles` | Kamailio’s own [TLS profiles](#tls-profiles): towards providers by name, and for the names that clients ask for. Both default to `{}`. |
| `idr.sip.gateway.tls.port` | Listener port for SIP over TLS, when the gateway has a certificate, from `tls.certificates` or a server profile. Defaults to `5061`. |
| `idr.sip.gateway.wss.port` | Listener port for SIP signaling over secure WebSocket (WSS), when the gateway has a certificate, from `tls.certificates` or a server profile. Set a port, for example `8443`, to enable the listener. The default `null` disables it. |
| `idr.sip.gateway.mediaPorts.from`, `idr.sip.gateway.mediaPorts.to` | UDP port range the gateway uses to relay media. Defaults to `20000` through `29999`, inclusive. A typical audio call uses four ports, one for RTP and one for RTCP on each side of the call. |
| `idr.sip.gateway.kamailioPorts.from` | First of 80 consecutive ports Kamailio uses internally. The default range is `64919` through `64998`. Choose a range clear of the gateway’s public SIP and media ports and the mesh SIP ports `5060` and `5061`. Changing this setting restarts Kamailio. |
| `idr.sip.gateway.transcoding` | Enabled by default. If the caller offers no audio codec both sides accept, rtpengine can convert between supported codecs. Set to `false` to require a common audio codec. Trunks and client groups using `dtmf = "inband"` require transcoding. |
| `idr.sip.gateway.protection.requestsPerSecond` | SIP request rate limit per source IP. Defaults to `30` requests per second. The gateway drops excess requests. |
| `idr.sip.gateway.protection.authFailures` | Number of wrong passwords for known users from one source IP within ten minutes that triggers a ban. Defaults to `5`. |
| `idr.sip.gateway.protection.banTime` | Duration of an authentication ban, in seconds. Defaults to `3600` (one hour). |
| `idr.sip.gateway.emergencyNumbers` | List of exact emergency numbers, empty by default. The Request-URI and `To` header must contain the same listed number. These calls bypass `maxCalls` and the trunk’s `outboundNumbers` restrictions, and still count toward call limits. |
| `idr.sip.gateway.trunkChecks.interval`, `idr.sip.gateway.trunkChecks.failures` | For outbound trunks with DNS SRV checks enabled, `interval` sets the time between SIP `OPTIONS` probes (default `30` seconds). After `failures` consecutive unanswered probes (default `2`), the gateway marks the target down. Any SIP reply to a later probe marks it up again. |
| `idr.sip.gateway.dialogTimeout` | Kamailio tracks a SIP dialog for `43200` seconds (12 hours) by default. In-dialog requests from either endpoint reset the timer. Media and the gateway’s own keepalives leave it running. Dialogs restored together from Valkey can retain their saved deadlines. |
| `idr.sip.gateway.drainLimit` | Maximum time in seconds that the old Kamailio process serves existing connections after a deployment starts its replacement. When the limit expires, the old process stops and closes any remaining connections. The default is one day (`86400`); `null` lets connections drain without a deadline. |
| `idr.sip.gateway.replicas.psk` | If the same gateway runs on several machines, give its instances the same WireGuard preshared key to share phone registrations. A call arriving at any instance can then reach a phone through the instance where it registered. With the default `null`, each instance knows only its own registrations. The key can be a [secret reference or source](../secrets/README.md#secrets-in-module-options). |
| `idr.sip.gateway.cdrs`, `idr.sip.gateway.captures`, `idr.sip.gateway.recordings` | `cdrs` configures call detail records. `captures` configures packet captures of SIP signaling and, optionally, media. `recordings` configures audio files for calls recorded by an application or trunk. See [Records](#records). |
| `idr.sip.gateway.packages.kamailio`, `idr.sip.gateway.packages.rtpengine`, `idr.sip.gateway.packages.valkey` | Override the packages used by the gateway. The defaults are IDR’s builds of Kamailio and rtpengine, and `pkgs.valkey` from Nixpkgs. Valkey stores active call state so rtpengine can restore calls after a restart. |

The gateway checks incoming calls against trunk addresses before client
domains. A trunk with `sources = top.idr-lib.allNetworks;` therefore treats
every source IP as a provider. The gateway exempts a trunk's listed sources
from rate limiting and authentication bans. With `sources = "auto";` and no
registration, it exempts the addresses of `host` and any DNS SRV targets.

Phones can still place emergency calls from a rate-limited or banned IP. The
group’s authentication requirements still apply. If authentication fails
while the IP is banned, the gateway blocks new emergency calls from that IP for
the rest of the ban.

A public gateway publishes a SIP listener only when at least one trunk or client
group uses its transport. It opens that listener to the combined `sources` of
those trunks and groups. A trunk with `sources = "auto";` opens its listener
to every source IP. The gateway then checks each request against the trunk's
current addresses.

Media can arrive from different addresses than SIP signaling. By default,
the gateway publishes its UDP media ports to all networks. If you know all
the media networks, list them on the gateway.

```nix
# nix/role/gateway/nixos-module.nix, in the gateway service
idr.network.links.physical.publish.sip-media.sources = [
  "192.0.2.0/24"
  "198.51.100.0/24"
];
```

The media ports stay published when you remove the last trunk or client
group. An active call can lose audio if the peer's source port changes
after you withdraw the publication. Wait for calls to end before narrowing
the list or setting `sip-media.enable = false`.

At startup, a public gateway uses the first public IPv4 address and the first public
IPv6 address that the service mesh reports for the host. If the mesh reports
only one address family, the gateway uses that family alone.

The gateway silently drops incoming SIP requests that it cannot associate with
a configured trunk or client group.

By default, the gateway sends a SIP `OPTIONS` request to each side of an active
call every 30 seconds. If two consecutive requests to the same side time out
or receive a `481` response, the gateway sends `BYE` to both sides.

Even with `pings` disabled, the gateway sends `BYE` to both sides if neither
sends media for one minute. For calls on hold, that timeout is one hour.

`idr.sip.gateway.rtpengine.settings` takes rtpengine's own
[options](https://github.com/sipwise/rtpengine/blob/mr13.5.1.31/docs/rtpengine.md)
by the sections of its configuration file. This example raises the two
timeouts above, in seconds: `timeout` for calls without media and
`silent-timeout` for calls on hold. The gateway refuses the options that its
call handover depends on, such as interfaces, ports and listeners.

```nix
# nix/role/gateway/nixos-module.nix, in the gateway service
idr.sip.gateway.dialogTimeout = 86400;
idr.sip.gateway.rtpengine.settings.rtpengine = {
  timeout = 120;
  silent-timeout = 7200;
};
```

### TLS profiles

A trunk over TLS presents a client certificate to its provider with a client
profile of the gateway, which it selects by `tlsProfile`. A profile takes
Kamailio's
[TLS parameters](https://www.kamailio.org/docs/modules/6.1.x/modules/tls.html).
Its files, `certificate`, `private_key`, `ca_list` and `crl`, are
[secrets](../secrets/README.md#secrets-in-module-options); public ones can
come from the repository. In the example below, declare `tls-sip-<role-id>`
in the gateway role with [`generate.acme`](../idr/certs/README.md) for
`trunks.example.com`. The carrier supplies the client credential and its
trusted root. For a private carrier using your own CA, use the
[client chain, private key and trust bundle](../idr/certs/README.md#certificate-authorities)
as `certificate`, `private_key` and `ca_list`.

```nix
# nix/role/voice/nixos-module.nix, in the voice service
idr.sip.gateways.main = {
  # ...
  trunks.carrier = {
    host = "sip.carrier.example";
    transport = "tls";
    tlsProfile = "carrier";
  };
};
```

```nix
# nix/role/gateway/nixos-module.nix, in the gateway service
idr.sip.gateway.tls = {
  certificates = [top.config.idr.secrets."tls-sip-${meta.id}".certificate];
  clientProfiles.carrier = {
    certificate.path = ./carrier-client.pem;
    private_key = {sopsFile = ./carrier.enc.json; key = "client_key";};
    ca_list.path = ./carrier-root.pem;
  };
  serverProfiles."trunks.example.com" = {
    verify_certificate = true;
    require_certificate = true;
    ca_list.path = ./carrier-root.pem;
  };
};
```

The gateway verifies the provider's certificate for the trunk's `host` using
the system's trusted CAs. A client profile can replace them with its
`server_name` and `ca_list`. `serverProfiles` maps a name that clients ask for,
a wildcard such as `"*.example.com"` or `default` to the parameters of
inbound TLS and WSS. Here, a client that asks for `trunks.example.com`, a name
of the gateway's certificate, must present a certificate from the carrier's
CA. The requirement binds only connections that ask for that name: a trunk's
`sources` and authentication still decide whose calls the gateway takes.

### Private carriers

Use separate gateway services and mesh IDs for private and public carriers.
On the IPsec gateway, take the attachment's port rules from the configured
private SIP service, `sip`.
[Configure the IPsec gateway](../ipsec/README.md#configure-the-ipsec-gateway)

```nix
# nix/role/sip/flake-module.nix
idr.meta.roles.sip.privateSipId = "222222222222";

# In the IPsec gateway's service
idr.ipsec.attachments.${top.self.idr.meta.roles.sip.privateSipId} = {
  addresses = ["100.64.10.1"];
  inherit (sip.idr.sip.gateway.ipsecRules) inbound outbound outboundLocal;
};
```

In the voice application, declare `idr.sip.gateways.customer` with the
private gateway's mesh ID. Set the trunk's `host` to the carrier's private IP
or a name the gateway can resolve. Set its `domain` and permitted `sources`
as for a public trunk.
On the SIP gateway, import the IPsec attachment alongside the application's
module. Here `ipsec` and `voice` are the IPsec gateway and application services.

```nix
# In the sip role
system.services."private-sip-${meta.id}" = {config, ...}: {
  imports = [
    ipsec.idr.ipsec.attachments.${meta.privateSipId}.module
    voice.idr.sip.gateways.customer.module
  ];
  idr.sip.gateway.privateAddresses = config.idr.ipsecAttachment.addresses;
};
```

To reach carriers through several IPsec gateways, import each attachment and
give the SIP workload the same address in all of them, because the gateway
takes one private address per family.

Kamailio and rtpengine use the private addresses for SIP listeners,
registration contacts and SDP. An IPv4 carrier can reach an IPv6 mesh
application. The gateway enforces trunk and client `sources` on the private
listeners. Its default configuration publishes no host ports and requests
no internet access.

For bearer-token phones, provide a route to the issuer's HTTPS discovery
and signing-key endpoints.

### Records

The gateway stores call detail records in `cdrs/`, packet captures in
`captures/`, and finished audio in `recordings/ready/` under
`/var/lib/idr-sip/<unit>/`. Use a filesystem with POSIX ACLs. With
[Impermanence](../preset/README.md#persistent-data), preserve this directory
to keep local records across reboots.

This example uploads completed call detail records to the `voice-records`
S3 bucket with an access key, and audio recordings to the same bucket with
the machine's AWS role. SIP packet captures stay on `gateway-1`.

```nix
# nix/role/gateway/nixos-module.nix, in the gateway service
idr.sip.gateway = {
  cdrs = {
    enable = true;
    s3 = {
      endpoint = "https://s3.eu-central-1.amazonaws.com";
      region = "eu-central-1";
      bucket = "voice-records";
      prefix = "cdrs/";
      accessKeyId = "AKIAIOSFODNN7EXAMPLE";
      secretAccessKey = {sopsFile = ./s3.enc.json; key = "secret";};
    };
  };
  captures.enable = true;
  recordings.upload = {
    remote = {
      type = "s3";
      provider = "AWS";
      region = "eu-central-1";
      env_auth = true;
      # The bucket exists; the role need not create buckets.
      no_check_bucket = true;
    };
    path = "voice-records/recordings";
  };
};
```

| Option | Purpose |
|---|---|
| `cdrs.enable` | Write a call detail record when a forwarded call ends, including calls that go unanswered. Each record is one line of JSON. Calls the gateway rejects before forwarding have no record. Disabled by default. |
| `captures.enable`, `captures.media` | Set `captures.enable = true` to write SIP messages to pcap files. Messages are readable even when the connection uses TLS or WSS. Set `captures.media = true` to also capture media packets in separate files. Both options default to `false`. SIP captures can contain credentials and bearer tokens, so restrict access to the files and their upload's remote. |
| `cdrs.rotation`, `captures.rotation` | Set how often the gateway starts a new CDR file or packet capture file, respectively. Each interval defaults to `3600` seconds (one hour). |
| `recordings.fileName` | Path template for audio recordings, relative to `recordings/ready/` and without the file extension. Defaults to `%Y-%m-%d/%H%M%S-%{party}-%c-%t`. |
| `recordings.format` | Audio file format. Defaults to `"wav"`. Set to `"mp3"` for MP3 recordings. |
| `cdrs.upload`, `captures.upload`, `recordings.upload` | Upload completed files of this kind through an [rclone remote](https://rclone.org/docs/): `remote` takes the backend's `type` and its options, where an option that is a secret, such as `secret_access_key`, takes a [secret](../secrets/README.md#secrets-in-module-options); `path` is the destination in the remote, such as a bucket. |
| `cdrs.s3`, `captures.s3`, `recordings.s3` | The short form for S3: upload completed files of this kind to an existing S3 bucket. Set `endpoint`, `bucket`, `accessKeyId` (a string), and `secretAccessKey` (a [secret reference or source](../secrets/README.md#secrets-in-module-options)). `region` defaults to `"us-east-1"` and `prefix` to `""`. The example above stores CDR files under `cdrs/gateway-1/gateway-<role-id>/` in the `voice-records` bucket. |

Each configured uploader runs as a separate user on the host’s network.
It receives only the directory and credentials for its kind of record.
Every 30 seconds, it checks for completed files. CDR and capture files
become eligible one rotation interval plus 15 seconds after their last
change. Finished audio recordings are eligible on the next run.

After a successful upload, the gateway removes the local file. Failed uploads
are retried while the file remains on disk, even if collection has been
disabled and an upload is still configured. If free space falls below
`idr.sip.gateway.keepFree`, the gateway may delete the oldest completed files
before they are uploaded.

**Call detail record fields**

| Fields | Meaning |
|---|---|
| `callId`, `gateway`, `application` | SIP Call-ID, gateway hostname, and application mesh ID. |
| `direction`, `caller`, `called` | `inbound` or `outbound`, the caller, and the destination dialed. |
| `trunk`, `clients`, `user` | Trunk name or client-group name. For a phone call, `user` identifies the phone account when known. |
| `start`, `answer`, `end`, `duration` | Unix timestamps in seconds. `duration` counts seconds from answer to end. For an unanswered call, `answer` is `null` and `duration` is `0`. |
| `status` | `200` for an answered call. For an unanswered call, the final SIP status returned to the caller. |
| `endedBy`, `reason` | `endedBy` is `public`, `application`, or `gateway`. `reason` is `bye`, `cancel`, `rejected`, `pings`, `media`, or `timeout`. |

**Recording files**

The first audio channel contains the trunk or phone side of the call. The
second contains the application side. If rtpengine or the recording daemon
is replaced during a call, the recording continues in a new file. An
interrupted recording that cannot be repaired moves to
`recordings/.unrepaired/` and is not uploaded; the journal of the gateway's
recording unit names it.

- `%Y`, `%m`, `%d`, `%H`, `%M`, and `%S` use the recording’s UTC start
  time. `%c` is the SIP Call-ID and `%t` is `mix`. Every template must
  include `%H`, `%M`, `%S`, `%c`, and `%t`.
- `%{application}` is the application mesh ID, `%{party}` is the trunk or
  client group, and `%{direction}` is `inbound` or `outbound`. `%{caller}`
  and `%{called}` are the calling and dialed numbers.
- Use `/` to create subdirectories. Combine `%c`, `%{caller}`, or
  `%{called}` with other text in the same path component, for example
  `call-%c`. If the Call-ID or numbers would make a generated filename
  exceed 255 bytes, the gateway returns SIP `400`. Emergency calls continue
  without recording.

### Monitoring

The gateway refreshes `/run/idr-sip-<unit>/status.json` about every ten seconds.
For each application instance, `applications` shows its health and active call
count. `registrations` shows whether provider accounts are registered, and
`trunks` shows which checked servers are responding. `bannedAddresses` counts
banned IPs. After a deployment, `kamailio.generations` shows which Kamailio
process is current and which are still draining. `version` is the version of
the file's format, 1 now.

The gateway writes its Prometheus metrics to `/run/idr-sip-<unit>/metrics.prom`.
On a machine with a [telemetry collector](../telemetry/README.md), these are
metrics of the service’s source. For the `gateway` service on `gateway-1`,
each series has the labels `gateway="gateway-<role-id>"`,
`source="gateway-<role-id>"` and `machine="gateway-1"`.

The `idr-sip` alert group includes two alerts for records. When
`IdrSipRecordsWaiting` fires, the `kind` label identifies the CDRs, captures
or recordings waiting for upload. `IdrSipRecordsDeleted` reports deletions
to maintain `keepFree`. Check the gateway journal for the paths of files
that may have been deleted before upload.

### Deployments

The gateway can reload routing rules for applications, trunks and client groups
while it is running. For example, adding a number to an existing trunk’s
`numbers` list takes effect for new calls without restarting Kamailio.

The gateway starts a replacement Kamailio process alongside the running one
when a deployment changes the Kamailio package, its SIP routing script, or
a startup setting such as `idr.sip.gateway.protection.banTime`.
The replacement accepts new SIP connections. The old process continues
serving existing public connections until they close or
`idr.sip.gateway.drainLimit` expires. At that point it closes any remaining
connections, and clients can reconnect to the replacement. During the
Kamailio switch, rtpengine continues carrying media for active calls.

If the replacement fails to start, the current Kamailio process keeps
serving calls. The gateway waits five minutes before retrying the same
Kamailio configuration. Deploying a corrected configuration lets it try
again sooner.

When a deployment changes the rtpengine package, `idr.sip.gateway.mediaPorts`,
`idr.sip.gateway.privateAddresses` or `idr.sip.gateway.rtpengine.settings`,
the gateway starts a replacement rtpengine before stopping the old process.
Active calls keep their existing media ports. New calls use the configured
port range.

A full rtpengine restart interrupts media while the process starts and
restores active calls from Valkey.

Replacing or restarting rtpengine interrupts media for active browser calls
because rtpengine restores the call without its ICE session state. The browser
stops sending media on the old path 30 seconds after its last successful
consent check.

### Recover a UDP trunk call on another machine

Run the same private gateway on two machines and one dedicated Valkey call
store on a third. Both candidates need the same mesh ID, private addresses,
signaling ports, media range and application configuration.

Set `failover = true` on the IPsec attachment. On both gateway machines,
add the recovery configuration to the private gateway. Generate one shared
key for both candidates and a separate WireGuard PSK for the store.

```nix
# nix/role/sip-calls/flake-module.nix
idr.meta.roles.sip-calls.sipCallsId = "c01157a7e001";

# In the private-sip service on both candidates
idr.sip.gateway.recovery = {
  key = {
    sopsFile = ./sip-recovery.enc.json;
    key = "key";
    generate.random.bytes = 32;
    rotate = null;
  };
  store = {
    id = top.self.idr.meta.roles.sip-calls.sipCallsId;
    psk = {sopsFile = ./store-peer.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
};
```

Recovery enables single-owner operation and derives keys for topology
hiding, Digest nonces and registered contacts from the shared secret.
Drain calls before switching from the gateway's local Valkey or rotating
the shared key. Existing route headers depend on it.

Import the generated store module on the third machine. With Impermanence,
keep the store on persistent storage so a reboot preserves the dialogs and
media sessions the standby needs to take over calls.

```nix
# In the sip-calls role
system.services."sip-calls-${meta.id}" = {
  imports = [
    top.self.nixosConfigurations.gateway-1.config.system.services."private-sip-${top.self.idr.meta.roles.sip.id}".idr.sip.gateway.recovery.store.module
  ];
  idr.dataDirs.default.path = "/persist/sip-calls-${meta.id}";
};
```

Drain calls before moving an existing store to a new directory. The store
listens on mesh TCP port 6379 by default. Change it with
`recovery.store.port`. A SOPS source supplies
the peer PSK to both services. For a runtime reference, also set
`idr.mesh.peers.<gateway-id>.psk` on the store.

The new owner restores the negotiated RTP sockets of confirmed UDP trunk
calls before accepting new calls. The endpoints and store must stay available,
and routing and takeover must complete within rtpengine's media `timeout`,
60 seconds by default.
TCP, TLS and WebSocket peers must reconnect. Browser media also requires ICE
renegotiation.

The active gateway refreshes `/run/idr-sip-<unit>/ready` while Kamailio can
reach rtpengine and the store confirms the gateway ID. A store outage can
lose new call state. A prolonged outage can cause the owner to yield, and
recovery must then wait for the store.
