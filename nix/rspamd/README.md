## Rspamd

[Rspamd](https://docs.rspamd.com/) scores a message and recommends an
action. The mail gateway decides whether to accept it, add a header or
refuse delivery.

### A pair of scanners

Enable the same role on two or more machines. Each scanner serves requests
and keeps its own history and caches. Give each a separate
[persistent directory](../systemd/README.md#data-directories-of-modular-services).
Scanning mail from the internet also requires the
[resolver](#dns-and-shared-state) below. Without it, every such message
starts with 4.5 points, and SPF, DKIM and DMARC cannot be checked.
The `scan` role declares the scanners' mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/scan/flake-module.nix
idr.meta.roles.scan.scanId = "111111111111";
```

```nix
# In the scan role, on machines with /persist
system.services."scan-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.rspamd];
  idr.mesh = {
    id = meta.scanId;
    rolling.enable = true;
  };
  idr.dataDirs.default = {
    path = "/persist/scan-${meta.id}";
    requiredMount = "/persist";
  };
  idr.rspamd = {
    local."actions.conf" = {
      add_header = 7;
      reject = 16;
    };
    files."rspamd.local.lua" = ./rules.lua;
    clients.mail = {
      meshId = top.self.idr.meta.roles.mail.mailId;
      psk = {
        sopsFile = ./mail.enc.json;
        key = "psk";
        generate.wireguard.psk = true;
      };
    };
  };
};
```

Keep the PSK in its own SOPS file. The mail machines read it too.
[Generate the key](../../docs/key-rotation.md#generated-secrets) with
`idr-rotate-keys --initialize`, commit the encrypted file and deploy both
roles. The grant opens the scan port (`port`, TCP 11333) to the mail
gateway. The controller listens on loopback (`controllerPort`, TCP 11334).

Write the contents of Rspamd's [configuration files](https://docs.rspamd.com/configuration/)
as Nix attributes. Files in `local` go into `local.d` and merge with
the defaults. Files in `override` go into `override.d` and replace the
settings they name. Keep the filename extension and omit the surrounding
`actions` block. The example recommends a spam header at score 7 and
rejection at 16. Give sizes in bytes and durations in seconds. `files`
adds [Lua rules](https://docs.rspamd.com/developers/writing_rules/) and
plugins under their upstream paths.

### Mail gateway

Add the scanner's policy to the existing [KumoMTA role](../kumomta/README.md#a-gateway-and-its-clients).
Take the client module from any one of the scanner machines.

```nix
# nix/role/mail/nixos-module.nix, in the mail service
imports = [
  top.self.nixosConfigurations.scan1.config.system.services."scan-${top.self.idr.meta.roles.scan.id}".idr.rspamd.clients.mail.kumomtaModule
];
idr.rspamd-kumomta.timeout = "15s";
```

KumoMTA scans once per SMTP transaction, including submissions from
applications, before splitting recipients. HTTP submissions bypass
this hook. The gateway removes sender-supplied `X-Spam` headers from
accepted messages.

| Scan result | SMTP handling |
|---|---|
| `no action` or `greylist` | Continue processing the message |
| `add header` | Add `X-Spam: Yes` |
| `rewrite subject` | Add `X-Spam: Yes` and apply the suggested subject |
| `reject` | Reject with 550 |
| `soft reject`, unknown action, timeout or scan failure | Defer with 451 so the sender can retry |
| Message acceptable, but its header is malformed | Reject with 550 |

The `greylist` action alone means the score reached the threshold.
With a shared store, the greylisting module can remember delivery
attempts and request a retry with `soft reject`.

Rspamd ends a scan after `local."options.inc".task_timeout`, 8 seconds by
default, with `soft reject`, or with `reject` if the score already reached
it. Keep the gateway's `timeout`, which limits the whole request, longer.

KumoMTA's HTTP client requires UTF-8. Messages containing invalid UTF-8
get a 451 response. Set Rspamd's `local."options.inc".max_message` at
least as high as the listener's `max_message_size`.

For a gateway with its own `smtp_server_data` handler or another HTTP
client, import the scanner's `idr.rspamd.clients.mail.module` instead.
Inside the service, `config.idr.rspamd-client.mail.url` gives the
[scan endpoint](https://docs.rspamd.com/developers/protocol/).
The host `<id>.mesh`, with the scanners' ID, resolves to ready scanners.
Resolve again and retry another instance if a connection fails.

From the client's namespace, send the whole message and supply the
original SMTP peer and envelope. Repeat `Rcpt` for each recipient.

```sh
curl --fail --data-binary @message.eml \
  -H 'IP: 192.0.2.41' -H 'Helo: mx.example.com' \
  -H 'From: alice@example.com' -H 'Rcpt: bob@example.net' \
  "http://<id>.mesh:11333/checkv2"
```

Read the JSON `action` even on HTTP 200. Only trusted senders should have
access to the scan port since they supply this information.

### DNS and shared state

For mail from the internet, give the scanner a resolver that can answer
for public names. For example, grant the scanners' mesh ID a client named
`scan` on a [PowerDNS Recursor](../pdns-recursor/README.md#dns-for-mesh-workloads)
and import it on the scanners.

```nix
# In the scan service
imports = [
  top.self.nixosConfigurations.dns1.config.system.services."resolver-${top.self.idr.meta.roles.resolver.id}".idr.pdns-recursor.clients.scan.module
];
idr.pdns-recursor-client.scan.forward = ["."];
```

The proxy worker and the external checks `rbl`, `asn` and `fuzzy_check`
default to disabled. Before enabling an external check, decide which
message data may leave the service and provide the necessary DNS or
[egress access](../envoy/README.md#gateways).

In Rspamd's default configuration, Bayes, greylisting and rate limits need
a [Redis backend](https://docs.rspamd.com/configuration/redis/). Give all
scanners the same one. This example uses a dedicated
[Valkey server](../valkey/README.md#a-single-server).

```nix
# In the store service
idr.valkey.clients.scan = {
  meshId = top.self.idr.meta.roles.scan.scanId;
  psk = {sopsFile = ./scan.enc.json; key = "psk"; generate.wireguard.psk = true;};
  passwords = [{sopsFile = ./scan.enc.json; key = "password"; generate.password = {};}];
};

# In the scan service, written as {config, ...}: { ... }
imports = [
  top.self.nixosConfigurations.store1.config.system.services."store-${top.self.idr.meta.roles.store.id}".idr.valkey.clients.scan.module
];
idr.valkey-client.scan.onChange = "reload";
idr.rspamd.local = {
  "redis.conf" = let
    redis = config.idr.valkey-client.scan;
  in {
    servers = "${redis.host}:${toString redis.port}";
    username = redis.user;
    password = redis.password;
  };
  "classifier-bayes.conf".autolearn = true;
};
```

Bayes takes effect after learning 200 messages each of spam and ham.
`autolearn = true` learns rejected mail as spam and mail with a negative
score as ham. If you give it an object of thresholds instead, include
`require_queue_id = false`, because the gateway sends no queue ID.

To train Bayes with `rspamc` or use the web interface, open the controller
to a [mesh peer](../mesh/README.md) and give it a password.

```nix
# nix/role/trainer/flake-module.nix
idr.meta.roles.trainer.trainerId = "666666666666";

# In the scan service
idr.rspamd.local."worker-controller.inc" = {
  bind_socket = "*:11334";
  password = {sopsFile = ./controller.enc.json; key = "password"; generate.password = {};};
};
idr.mesh.peers.${top.self.idr.meta.roles.trainer.trainerId} = {
  psk = {sopsFile = ./trainer.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.controller = {proto = "tcp"; port = 11334;};
};
```

Keep the store's data when replacing a scanner. For an existing Redis
service, set `servers` and `username` directly and give `password` a
[secret](../secrets/README.md#secrets-in-module-options). To scan
attachments, connect [ClamAV](../clamav/README.md#rspamd).

### A local scanner

For one scanner without the mesh, put it in the same
[private namespace](../network/README.md#place-a-service) as the mail
processor. Here the existing processor reads the scan URL from
`RSPAMD_URL`. The outer `config` is the machine configuration.

```nix
# In the processor role, on one machine
idr.network.namespaces."filter-${meta.id}" = {};
system.services."scan-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.rspamd];
  idr.network.join = "filter-${meta.id}";
  idr.dataDirs.default = {path = "/persist/scan-${meta.id}"; requiredMount = "/persist";};
  idr.rspamd.clients.processor = {};
};
system.services."processor-${meta.id}" = let
  scan = config.system.services."scan-${meta.id}";
in {config, ...}: {
  imports = [scan.idr.rspamd.clients.processor.module];
  idr.network.join = "filter-${meta.id}";
  systemd.service.environment.RSPAMD_URL = config.idr.rspamd-client.processor.url;
};
```

Omit the mesh ID, or retain it with `idr.mesh.enable = false;`. Only
share the namespace with trusted processes because they can also reach
the controller.

### Operation

Add a scanner by enabling the role on a new machine. Before retiring one,
check that the other instances are ready and have enough capacity. Keep
its data directory for a replacement that needs the same local history.

Rspamd reloads changed rules and the values of secrets in them. Changing
a listening port or the package restarts the service. With
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
enabled, replicas restart in turn.

Run `idr-rotate-keys --generated` for due PSKs and passwords, then deploy
all affected machines. [Valkey](../valkey/README.md#users-and-passwords)
accepts overlapping generated passwords. With `onChange = "reload"` on its
client, as above, each scanner reloads when the password changes. For
manual credentials, add the new password to the store first. Once all
servers accept it, switch the scanners. Retire the old password after every
scanner can use the new one.

With [monitoring](../../docs/monitoring.md) enabled, the collector
scrapes `/metrics` from the controller over loopback. Keep the controller
enabled and allow `127.0.0.1` or `::1` in any `secure_ip` or `trusted_ips`
list you set. If the lists have no common loopback address, IDR omits
the scrape and the slow-scan alert. Check the resolver and upstream
services if `IdrRspamdScansSlow` fires.
