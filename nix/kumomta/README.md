## Mail gateways

A mail gateway runs [KumoMTA](https://kumomta.com) on the
[IDR service mesh](../mesh/README.md) or in a private network namespace.
Applications on the mesh submit mail over SMTP without credentials or TLS.
The mesh encrypts the connection, and the gateway knows each application by
its mesh address. The
gateway signs their mail with DKIM and delivers it to the recipients' MX hosts
or through a provider. It also takes the mail of the applications' own
domains, from the internet and from other applications, and delivers it to
them over the mesh.

The gateway runs KumoMTA as upstream's
[example configuration](https://docs.kumomta.com/userguide/configuration/example/)
does: its policy helpers read data that you write as Nix attributes, in their
formats, and Lua of your own extends the policy.

### A gateway and its clients

The `mail` role runs the gateway. Its machines deliver directly to the
recipients' MX hosts, over IPv4 and IPv6: each needs a public name whose
addresses' PTR records give the name back. The roles declare their services'
mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/mail/flake-module.nix
idr.meta.roles.mail.mailId = "dddddddddddd";

# nix/role/billing/flake-module.nix
idr.meta.roles.billing.billingId = "aaaaaaaaaaaa";
```

```nix
# nix/role/mail/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.mail;
  cfg = config.idr.roles.${meta.name};
  billing = top.self.idr.meta.roles.billing;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the mail gateway";
    hostname = lib.mkOption {
      type = lib.types.str;
      example = "mx1.example.com";
      description = "Name of this machine's public addresses, which their PTR records give.";
    };
  };

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets."mail-${meta.id}".type = "zfs_fs";
    environment.systemPackages = [
      top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-kumomta
    ];

    system.services."mail-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.kumomta];
      idr.mesh.id = meta.mailId;
      idr.dataDirs.default = {
        path = "/p1/mail-${meta.id}";
        requiredMount = true;
      };

      idr.kumomta = {
        inherit (cfg) hostname;
        spool.flush = true;
        clients.billing = {
          meshId = billing.billingId;
          psk = {sopsFile = ./billing-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
          senders = ["example.com"];
        };
        dkimKeys."example.com".s1 = {
          generate = true;
          privateKey.sopsFile = ./dkim.enc.json;
          sign = true;
        };
      };
    };
  };
}
```

Each gateway machine enables the role with its name:
`idr.roles.${top.self.idr.meta.roles.mail.name} = {enable = true; hostname = "mx1.example.com";};`.

The gateway makes each client its mesh peer and opens its SMTP port to it. A
client may use the domains and addresses of its `senders` as envelope sender
and in the From header; `"*"` allows any, as for a mailing list that keeps
its authors' addresses, but the gateway signs only mail whose From the other
entries list. The gateway refuses its other mail with a temporary error,
which a client deployed with a new sender before the gateway retries. Mail
with a null envelope sender passes when its From does. The client's name is
its tenant in KumoMTA's queues and logs.

Keep the PSK in a SOPS file of its own, as the client's machine reads it
too. List machines of other projects in its `recipientMachines`. Give only
the gateways access to the private DKIM keys.

For the first deployment, omit `sign` until the selector's
[DNS record](#dns-records) is visible. Set `sign = true` on one selector
and deploy before sending client mail from that domain. Use a lowercase
domain in the client's `From` header. KumoMTA looks up the domain
case-sensitively in the lowercase signing map.

The example generates a 2048-bit RSA key. For Ed25519 set `algo = "ed25519"`.
To supply an existing pair,
omit `generate`, give `privateKey` the PEM secret and set `publicKey` to
the base64 value of the DNS record's `p=` field. To manage signing and
DNS independently, use KumoMTA's `dkim.domain` with `selector` and a
`filename` secret.

The gateway uses the `smtp` route for delivery on port 25 and the `mta-sts`
route for policies on port 443. Its spool and logs live on the
`p1/mail-<role-id>` dataset, in `/p1/mail-<role-id>/data`. Without
`idr.dataDirs.default`, IDR keeps `/var/lib/private/kumomta-mail-<role-id>`
across root resets with Impermanence.
The gateway keeps the logs' completed segments for `logRetentionDays`, 30 by
default.

### Applications

An application's service imports the module that the gateway offers for its
client, from a machine that runs the gateway. It finds the gateway in
`idr.kumomta-client.<name>`:

```nix
# nix/role/billing/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.billing;
  cfg = config.idr.roles.${meta.name};
  mail = top.self.nixosConfigurations.mail-1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the billing application";

  config = lib.mkIf cfg.enable {
    system.services."billing-${meta.id}" = {config, ...}: {
      imports = [
        mail.idr.kumomta.clients.billing.module
      ];
      idr.mesh.id = meta.billingId;
      # ... process.argv of the application
      systemd.service.environment = {
        SMTP_HOST = config.idr.kumomta-client.billing.host;
        SMTP_PORT = toString config.idr.kumomta-client.billing.port;
      };
    };
  };
}
```

The application sends SMTP without TLS or authentication. `host` is
`<gateway id>.mesh`, which resolves to the gateway's instances that take
mail; the gateway offers its clients no STARTTLS. The application retries a
submission that fails with a temporary error (4xx) or a failed connection,
as it gets while the gateway restarts, or keeps a queue of its own: common
SMTP libraries report such a failure without retrying. KumoMTA sends no
bounce messages: the application learns of its deliveries through a
[log hook](#kumomtas-configuration), and of later bounces by receiving the
mail of its envelope sender's domain.

### Receiving mail

The gateway takes the mail of whole domains for a client:

```nix
# nix/role/mail/nixos-module.nix, in the mail service
idr.network.links.physical.publish.smtp = {proto = "tcp"; port = 25; sources = top.idr-lib.allNetworks;};
idr.kumomta = {
  clients.billing.receive = {
    domains = ["billing.example.com" "*.billing.example.com"];
    port = 2525;
  };
  listener = let
    key = top.config.idr.secrets."tls-${meta.id}";
  in {
    tls_certificate = key.certificate.cert;
    tls_private_key = key;
  };
};
```

`*.billing.example.com` covers subdomains, and the entry without the wildcard
covers the domain itself. An exact entry takes precedence over a wildcard.

billing runs an SMTP server on port 2525, which its imported module opens to
the gateway. The gateway accepts the domain's mail from anyone who reaches
port 25 and from its clients, and delivers it to billing's ready instances,
without TLS on the mesh. While none is ready, the mail waits in the queue,
and goes out within minutes of one being ready again.
Point the domain's MX records at the gateway machines' names once they run
the change. The certificate, one of the
[project's certificates](../idr/certs/README.md#use-a-certificate) for those names,
serves STARTTLS to the internet; without it, KumoMTA uses a self-signed one.

With `billing.example.com` in its `senders` and an envelope sender such as
`bounces@billing.example.com`, billing receives the delivery reports of other
servers. The gateway accepts every recipient of the domain; mail that billing
refuses is logged, and its sender gets no report. The gateway does not verify
the SPF, DKIM or DMARC of the mail it receives; `policy` can, with KumoMTA's
[`mail_auth`](https://docs.kumomta.com/reference/policy-extras.mail_auth/),
which adds their results to the message's headers. billing cannot check SPF
itself, as it sees only the gateway's address.

### KumoMTA's configuration

Write KumoMTA's configuration under `idr.kumomta` in KumoMTA's own terms:

| Option | KumoMTA's | What IDR adds |
|---|---|---|
| `listener` | [`kumo.start_esmtp_listener`](https://docs.kumomta.com/reference/kumo/start_esmtp_listener/) | `listen`; `hostname`; the clients in `relay_hosts` and `peer` |
| `spool` | [`kumo.define_spool`](https://docs.kumomta.com/reference/kumo/define_spool/) | `name`, `path`; `kind = "RocksDB"` |
| `logs` | [`kumo.configure_local_logs`](https://docs.kumomta.com/reference/kumo/configure_local_logs/) | `log_dir`; `max_segment_duration` |
| `queues` | [queue helper](https://docs.kumomta.com/userguide/configuration/queuemanagement/) data | the client as tenant; the received domains |
| `shaping` | [shaping helper](https://docs.kumomta.com/userguide/configuration/trafficshaping/) data | after KumoMTA's default rules; `ehlo_domain`; the received domains |
| `dkim` | [DKIM helper](https://docs.kumomta.com/userguide/configuration/dkim/) data | default `headers`; signs the clients' mail only |
| `listenerDomains` | [listener domains helper](https://docs.kumomta.com/userguide/configuration/domains/) data | `relay_to` for the received domains |

Give a secret wherever KumoMTA takes a file name or a key, as in
`smtp_auth_plain_password` or a listener's `tls_private_key`: KumoMTA gets
the path of its file. KumoMTA does not trim files, so a password file must
not end with a newline. The build runs KumoMTA's own validation of the
configuration and refuses what it refuses.

To deliver through a provider, and to post delivery events to billing:

```nix
# nix/role/mail/nixos-module.nix, in the mail service
idr.network.links.physical.routes = {
  smtp.enable = false;
  mta-sts.enable = false;
  submission = {
    proto = "tcp";
    port = 587;
    destinations = top.idr-lib.allNetworks;
    masquerade = true;
  };
};
idr.kumomta = {
  queues.queue.default.routing_domain = "smtp.provider.example";
  shaping."smtp.provider.example" = {
    mx_rollup = false;
    smtp_port = 587;
    enable_tls = "Required";
    smtp_auth_plain_username = "relay";
    smtp_auth_plain_password = {sopsFile = ./provider.enc.json; key = "password";};
  };
  policy = ''
    -- The records of billing's mail only, before the hook takes them.
    kumo.on('should_enqueue_log_record', function(msg, hook_name)
      if hook_name == 'billing-events' and msg:get_meta('log_record').meta.tenant ~= 'billing' then
        return false
      end
    end)
    local log_hooks = require 'policy-extras.log_hooks'
    log_hooks:new_json {
      name = 'billing-events',
      url = 'http://${billing.billingId}.mesh:8080/mail-events',
      log_parameters = { meta = { 'tenant', 'invoice' } },
    }

    -- Keep billing's invoice number with the message, not in its headers.
    kumo.on('smtp_server_message_received', function(msg)
      local invoice = msg:get_first_named_header_value 'X-Invoice'
      if invoice then
        msg:set_meta('invoice', invoice)
        msg:remove_all_named_headers 'X-Invoice'
      end
    end)
  '';
};
```

```nix
# nix/role/billing/nixos-module.nix, in the billing service
idr.mesh.peers.${top.self.idr.meta.roles.mail.mailId}.inbound.http = {proto = "tcp"; port = 8080;};
```

All mail goes to the provider on port 587 with SMTP AUTH, except the mail of
received domains, which still goes to their clients. billing gets the
records of its mail, as its reception, deliveries and failures, and opens
port 8080 to the gateway for them. Without the `should_enqueue_log_record`
handler, the hook would take the records of all the gateway's mail.

`policy` is Lua in the terms of KumoMTA's documentation, with `kumo` at hand;
the option's description tells how its handlers and IDR's follow each other.
kumod, `kumo.dns` and Lua's HTTP clients share the workload's
[resolver](../network/README.md#resolve-names).

With `tsa.enable`, KumoMTA's
[traffic shaping automation](https://docs.kumomta.com/userguide/trafficshaping/automation/)
daemon runs in the workload, and the `automation` rules of the shaping data
take effect. Set `idr.dataDirs.tsa.path` to give its database a separate
directory. Otherwise IDR keeps the database across root resets with Impermanence.

A change of `capture`, `policy`, `spool`, `logs`, `listener.max_connections` or
`require_proxy_protocol`, `tsa.enable` or the package restarts kumod, and so
does a secret added to the configuration or removed from it. Any other
change reloads it, and new connections, messages and queues follow. kumod
finishes its sessions as it stops, and a single instance refuses connections
for the seconds of a restart.

### Twilio Email

Use a [Twilio Email](https://www.twilio.com/docs/email/api/getting-started)
account as a routing domain. Verify the From domain in that account and give
the gateway an API key that can send and list emails. Applications keep their
SMTP settings. This gateway uses two accounts through an
[Envoy egress](../envoy/README.md#gateways).

```nix
# nix/role/mail/nixos-module.nix, in the mail service with the clients as above.
# Here billingKeySid is the SID of the key in billing.enc.json.
imports = [top.inputs.idr.modules.service.envoy-gateways];
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./outbound-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress.hosts = ["comms.twilio.com:443"];
};
idr.network = {
  dns.upstream = null;
  links.physical.routes = {
    smtp.enable = false;
    mta-sts.enable = false;
  };
};
idr.kumomta = {
  twilio = {
    "company.invalid".apiKeySecret = {
      sopsFile = ./company.enc.json;
      key = "secret";
      generate.public = true;
      generate.script = ''
        issue-company-key --request-id "$IDR_REQUEST_ID" \
          --sid-file "$publicOut" --secret-file "$out"
      '';
    };
    "billing.invalid" = {
      apiKeySid = billingKeySid;
      apiKeySecret = {sopsFile = ./billing.enc.json; key = "secret";};
    };
  };
  queues.queue = {
    default.routing_domain = "company.invalid";
    "*".billing.routing_domain = "billing.invalid";
  };
};
```

For `company.invalid`, `issue-company-key` stands for your own
[idempotent CI generator](../secrets/README.md#run-a-generator-in-ci).
Write the SID alone to `$publicOut` and its secret to `$out`. The
generator must be able to return the same pair after a lost response.
IDR stores the SID in `secret_pub_unencrypted` and delivers both values
together. Leave `apiKeySid` unset for this account. For a key supplied
manually, set `apiKeySid` alongside the secret as shown for
`billing.invalid`.

Import the gateway's `idr.envoy.gateways.outbound.module` on Envoy. The
account name is local to the mail gateway. Use distinct names under
`.invalid` and keep each name with its account. Other routing domains keep
their usual SMTP handling. KumoMTA looks up one domain entry in addition
to `default`. If you add specific destination rules, include the client
overrides there too. Check overlapping wildcards before sharing a gateway.

Use this route for one recipient per transaction with a matching To, one
ASCII From (including its display name) that matches the envelope sender
and an explicit sender grant, and a subject. Send plain text, HTML or both,
with named attachments and named inline images. Twilio builds and signs
the outgoing email. Use SMTP for mail that
needs its original headers, envelope return path, Reply-To, Cc, Bcc,
signatures or literal Liquid templates. The gateway refuses unsupported
messages during SMTP submission. Received domains and inbox copies keep
their usual destinations.

SMTP acceptance means the gateway has saved the message. KumoMTA logs a
delivery when Twilio accepts the request. Use the operation ID or the
`kumo_id` tag in [Twilio Email](https://www.twilio.com/docs/email/api/operations-and-email-tracking)
for the recipient's result. The gateway tracks outcomes for seven days in
`twilio.sqlite` in its state directory. Failed connections can retry.
After an uncertain submission, including a crash during the request,
the gateway only looks up the result. Check it before sending again.
With monitoring enabled, the gateway alerts on delivery failures,
unconfirmed requests, paused accounts and delayed tracking.

Set `queues.tenant.<client>.retry_interval` and `max_age` to suit the
application. Keep the queue age shorter than the lifetime of a login code.
To rotate the generated pair, run `idr-rotate-keys --generated` in CI.
Deploy the new SID and secret together. Retire the old pair at Twilio
once all replicas use the new one. To retire a route, direct new mail
elsewhere and keep the account configured until its queues drain and any
pending receipts settle. Adding the first account or removing the last
restarts kumod.

### A shared inbox

For development, run one [Mailpit](https://mailpit.axllent.org/) inbox for
all gateway replicas. In `local` mode the gateway needs no SMTP provider,
provider credentials, public MX records or internet connection. It sets
neither physical routes nor an external DNS upstream. Without receiving
mesh clients the inbox is the only destination. Here the `inbox` role runs
both on a development machine, and the billing application imports the
client module of this gateway.

```nix
# nix/role/inbox/flake-module.nix
idr.meta.roles.inbox.mailId = "eeeeeeeeeeee";
idr.meta.roles.inbox.inboxId = "bbbbbbbbbbbb";

# nix/role/inbox/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."mail-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.kumomta];
  idr.mesh.id = meta.mailId;
  idr.kumomta = {
    hostname = "mail.internal";
    spool.flush = true;
    clients.billing = {
      meshId = top.self.idr.meta.roles.billing.billingId;
      psk = {sopsFile = ./billing-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      senders = ["example.com"];
    };
    capture = {
      mode = "local";
      meshId = meta.inboxId;
      psk = {sopsFile = ./mailpit.enc.json; key = "psk"; generate.wireguard.psk = true;};
      port = 1025;
    };
  };
};

disko.devices.zpool.p1.datasets."inbox-${meta.id}".type = "zfs_fs";
system.services."inbox-${meta.id}" = {
  imports = [config.system.services."mail-${meta.id}".idr.kumomta.capture.module];
  idr.dataDirs.default = {path = "/p1/inbox-${meta.id}"; requiredMount = true;};
  idr.mailpit = {
    httpPort = 8025;
    retention = {maxAge = "30d"; maxMessages = 100000;};
  };
};
```

For normal delivery with a copy in the same inbox, add this to the
public gateway in [A gateway and its clients](#a-gateway-and-its-clients),
keeping its MX or provider configuration.

```nix
# nix/role/mail/nixos-module.nix, in the mail service
idr.kumomta.capture = {
  mode = "copy";
  meshId = top.self.idr.meta.roles.inbox.inboxId;
  psk = {sopsFile = ./mailpit.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

Both modes keep delivery to receiving mesh clients. The inbox gets one
copy per accepted SMTP transaction, including incoming mail, attachments
and envelope recipients missing from the headers, which Mailpit shows as
Bcc. Sender checks and policy refusals apply. The copy precedes per-recipient
edits and DKIM signing. Leave `deferred_queue` and `deferred_spool` off,
including in the listener's `peer` and `via` blocks.

Import `capture.module` from just one replica. On another machine use
`top.self.nixosConfigurations.mx1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}".idr.kumomta.capture.module`.
It runs `modules.service.mailpit`, sets the SMTP port and allows the gateway
mesh ID to submit. Keep one writer for the SQLite database. Without a data
directory mapping, Impermanence preserves the service's state. For a
[Ceph RBD mount](../ceph/README.md#clients) supplied at
`/srv/mail-<role-id>`, replace the ZFS dataset and mapping with this mapping.

```nix
# nix/role/inbox/nixos-module.nix, in the inbox service
idr.dataDirs.default = {
  path = "/srv/mail-${meta.id}/inbox";
  requiredMount = "/srv/mail-${meta.id}";
};
```

[Mailpit prunes](https://mailpit.axllent.org/docs/configuration/email-storage/)
in the background at either limit shown above. Set either to `null` to
remove that limit. Age takes hours or days. Neither limit caps disk use.
Size storage for the retained volume including attachments, SQLite's
write-ahead log and space to reclaim deleted pages. Give the inbox and
gateway spools separate capacity so a full inbox cannot fill a spool.

Monitor `idr-kumomta mail-<role-id> queue-summary` on each replica. While Mailpit is
down, the `idr-capture.invalid` queue retries independently and grows on
each gateway until delivery resumes or copies reach KumoMTA's default
queue age of seven days. A full spool can stop acceptance. An SMTP retry
after a lost acknowledgement can duplicate a copy. Reserve
`idr-capture.invalid` for the inbox.

Changing modes restarts kumod. Local mode suppresses new external
deliveries and holds earlier SMTP deliveries for retry until they expire
or external delivery resumes. Drain the capture queue before removing
`capture` or moving to another inbox. With capture omitted, new mail
follows normal delivery and queued copies stay off external routes.
To keep browsing the stored mail after removing capture, replace the
`capture.module` import with `top.inputs.idr.modules.service.mailpit`
and set `idr.mesh.id = meta.inboxId;`.

### Inbox access

HTTP is closed by default. Without OIDC, grant only trusted mesh peers
access to the entire Mailpit UI and API. In this example the viewer imports
the inbox's [peer module](../mesh/README.md) and opens
`http://<id>.mesh:8025/`, with the inbox's ID.

```nix
# nix/role/viewer/flake-module.nix
idr.meta.roles.viewer.viewerId = "cccccccccccc";

# nix/role/inbox/nixos-module.nix, in the inbox service
idr.mesh.peers.${top.self.idr.meta.roles.viewer.viewerId} = {
  psk = {sopsFile = ./viewer.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.mailpit = {proto = "tcp"; port = 8025;};
};
```

For group access use a dedicated hostname on an [Envoy ingress](../envoy/README.md)
that selects TLS chains by server name. Here the ingress already serves
[Authelia](../authelia/README.md) and has a wildcard certificate for both
hosts. Only the ingress gets HTTP access.

```nix
# nix/role/inbox/nixos-module.nix, in the inbox service
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ingress.tlsListeners = ["https"];
};
idr.mailpit.oidc = {
  gateway = "public";
  host = "mail.example.com";
  issuer = "https://auth.example.com";
  clientId = "mailpit";
  clientSecret = {sopsFile = ./mailpit-oidc.enc.json; key = "client";};
  cookieSecret = {
    sopsFile = ./mailpit-oidc.enc.json;
    key = "cookie";
    generate.random.bytes = 32;
    rotate = null;
  };
  readGroups = ["staff"];
  writeGroups = ["admins"];
};

# In the ingress service
imports = [
  top.self.nixosConfigurations.inbox.config.system.services."inbox-${top.self.idr.meta.roles.inbox.id}".idr.envoy.gateways.public.module
];
```

Only the ingress replicas need the cookie key and client secret. Give
them the same SOPS file.
Envoy uses the key to protect encrypted session cookies. Rotating the key
makes users sign in again. Envoy verifies the ID token's signature, issuer,
audience and expiry before checking its groups.
The default back channel uses the ingress's HTTPS listener on `[::1]:443`.
Set `issuerPort` or `caBundle` for another port or a private CA. For an
issuer elsewhere, name its trusted Envoy cluster in `issuerCluster` and set
`authorizationEndpoint`, `tokenEndpoint` and `jwksUri` from discovery if the
paths differ from Authelia's. Register the client with the digest of its
secret and include groups in its ID tokens.

```nix
# In the auth service
idr.authelia.settings.identity_providers.oidc = {
  claims_policies.mailpit.id_token = ["groups"];
  clients = [{
    client_id = "mailpit";
    client_secret = {sopsFile = ./clients.enc.json; key = "mailpit-digest";};
    claims_policy = "mailpit";
    authorization_policy = "one_factor";
    redirect_uris = ["https://mail.example.com/oauth/callback"];
    scopes = ["openid" "groups"];
    require_pkce = true;
    pkce_challenge_method = "S256";
    consent_mode = "implicit";
    token_endpoint_auth_method = "client_secret_basic";
  }];
};
```

Readers and writers can browse, search, download and see live updates.
Opening mail marks it read for everyone. Only writers can otherwise change
read status, manage tags or delete mail. Envoy denies submission and relay
for both groups even if the UI offers those controls. Other users have no
access. Visit `/oauth/logout` to clear the inbox session.

### Replicas

Enable the role on several machines, or declare the service under several
names on one, with rolling restarts:

```nix
# nix/role/mail/nixos-module.nix, in the mail service
idr.mesh.rolling.enable = true;
```

To grow, deploy the same machine configuration to another VM with its own
network address and fresh persistent storage. The mesh generates a name on
first start and advertises the instance to applications once it is ready.
A deployment restarts instances by turns. Each has its own spool and
throttles. Queued mail stays on the disk of the instance that accepted it.

With [Ceph](../ceph/README.md), give each VM its own RBD image as the
persistent disk holding `/p1/mail-<role-id>`. To replace a failed VM, ensure it can
no longer write to the image, then attach that same disk to its replacement.
The disk carries the generated name and the spool. KumoMTA resumes delivery
when it starts. Each image needs a single writer.

For direct delivery, configure the new machine's public name and DNS
records. Gateways can share a `hostname` when it resolves to all their public
addresses and each address has that name as its PTR. Add the new machine
to the receiving domains' MX records if it has its own name.

A stopped instance keeps its queued mail until it runs again. Before you
remove one for good, let it deliver what it holds. Remove its MX record
or its addresses from the shared name, and make it refuse new mail on
that machine, with an option of the role:

```nix
# nix/role/mail/nixos-module.nix, in options.idr.roles.${meta.name}
retire = lib.mkEnableOption "refusing new mail, before this machine's instance is removed";

# In the mail service
idr.kumomta.policy = lib.mkIf cfg.retire ''
  kumo.on('smtp_server_connection_accepted', function()
    kumo.reject(421, '4.3.2 this instance retires, try another')
  end)
'';
```

```nix
# nix/machine/mail-2/configuration.nix
idr.roles.${top.self.idr.meta.roles.mail.name}.retire = true;
```

Applications retry, and reach another instance in time. Once
`idr-kumomta mail-<role-id> queue-summary` shows nothing queued there, disable the role
on the machine and remove this line. Mail that a remote site keeps deferring
stays queued until its `max_age`, a week by default;
`idr-kumomta mail-<role-id> bounce --everything --reason retired` gives it up sooner.

### Outside the mesh

Run either service independently in a [private namespace](../network/README.md).
For direct internet delivery, give the gateway DNS and routes for SMTP and
MTA-STS. Omit them for an isolated gateway.

```nix
# nix/role/mail/nixos-module.nix, in place of the mail service above
idr.network.namespaces = {"mail-${meta.id}" = {}; "inbox-${meta.id}" = {};};
system.services."mail-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.kumomta];
  idr.dataDirs.default = {path = "/persist/mail-${meta.id}"; requiredMount = "/persist";};
  idr.network = {
    join = "mail-${meta.id}";
    dns.upstream = "physical";
    links.physical.routes = top.idr-lib.uplinkRoutes {
      smtp = {proto = "tcp"; port = 25;};
      mta-sts = {proto = "tcp"; port = 443;};
    };
  };
  idr.kumomta.hostname = "mx1.example.com";
};
system.services."inbox-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.mailpit];
  idr.dataDirs.default = {path = "/persist/inbox-${meta.id}"; requiredMount = "/persist";};
  idr.network.join = "inbox-${meta.id}";
};
```

With `idr.kumomta.tsa.enable`, map `idr.dataDirs.tsa` to a separate
directory on the same persistent mount. Only trusted programs should
share these namespaces. In `mail-<role-id>`, loopback permits SMTP relay on
port 25 and administration on port 8000. In `inbox-<role-id>`, submit
directly to Mailpit on port 1025 and browse the inbox on port 8025.
The gateway's named clients, DKIM signing for them, Twilio delivery,
`capture` and the inbox's OIDC ingress use the mesh.

### DNS records

For each internet gateway, its public name, `hostname`, resolves to each of the
machine's public addresses, with A and AAAA records, and each address's PTR
record gives the name. kumod delivers over IPv6 to MX hosts that have an IPv6
address, and many refuse mail from an address without a PTR record. A machine
without one for its IPv6 address delivers over IPv4 only with
`shaping.default.ip_lookup_strategy = "Ipv4Only";`. For each sending domain,
publish:

- an SPF record that lists the gateway machines' addresses, or those of the
  provider: `v=spf1 a:mx1.example.com a:mx2.example.com -all`;
- the public key of each DKIM selector, as `s1._domainkey.example.com`;
- a DMARC policy, as `_dmarc.example.com`.

A received domain's MX records name the gateway machines.
Publish an [MTA-STS policy](../mta-sts/README.md) to tell supporting
senders which MX names to accept and when to require verified STARTTLS.

Before deploying each generated `dkimKeys` selector, run the
[generator](../secrets/README.md#run-a-generator-in-ci) in the owning
checkout. This command prepares `s1` for the mail role above.

```sh
idr-rotate-keys --only 'nix/role/mail/dkim.enc.json#s1._domainkey.example.com'
```

Commit the encrypted JSON file. The SOPS field defaults to the record
name without the trailing dot. Use `privateKey.key` to choose another.
The [PowerDNS role](../pdns/README.md#record-ownership) can import the
public TXT records from any gateway. This gateway offers records only
for `example.com.`. For several zones select the entries belonging to
each zone by name, such as `mail.idr.dns.records."s1._domainkey.example.com"`.

```nix
# In the dns service
idr.pdns.provision.zones."example.com.".imports = let
  mail = top.self.nixosConfigurations.mail-1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}";
in lib.attrValues mail.idr.dns.records;
```

Set `ttl` on a selector to change its initial TTL from 300 seconds.
Before signing, verify the TXT answer on every authoritative server
and allow cached negative answers to expire.

### Operation

The role installs `idr-kumomta`, which runs KumoMTA's
[`kcli`](https://docs.kumomta.com/reference/kcli/) against a gateway on the
machine, by the name of its service. Run it as root:

```console
# idr-kumomta mail-<role-id> queue-summary
# idr-kumomta mail-<role-id> bounce --domain example.org --reason "domain retired"
```

kumod writes its logs as zstd-compressed JSON lines, a file per segment, in
the `logs` directory of its data, as `/p1/mail-<role-id>/data/logs`; read them with
`zstdcat`.

Rotate a DKIM key with a fresh selector.

1. Add `s2` alongside `s1`, leaving `sign` on `s1`. Generate the new
   pair and deploy. Wait for [DNS publication](#dns-records).
2. Move `sign = true` to `s2` in one deployment. Check that mail from
   every gateway verifies with `s2`. Switching between prepared keys
   reloads kumod. Adding or removing secret groups can restart it.
3. Keep both records until a few days after the queues have emptied.
   Remove `s1` from `dkimKeys`. PowerDNS imports are additive, so retire
   the old TXT set explicitly in that deployment if you own the whole set.

   ```nix
   # In the dns service
   idr.pdns.provision.zones."example.com.".rrsets."s1._domainkey.example.com.".TXT.mode = "retire";
   ```

   Remove the retirement declaration once every authority has dropped
   the record.

Renewed certificates and changed passwords apply with
the deployment, without a restart. A client's PSK rotates as
[a peer's](../../docs/mesh-operations.md#rotate-a-psk) does. The gateway and
its clients deploy in any order: until the gateway follows, a new client
deployed first cannot connect, and one with a new sender gets temporary
refusals.

A new IDR release that updates KumoMTA restarts kumod, by turns with
replicas; the spool carries over. The data directory's ZFS snapshots are
the [backup](../backup/README.md). A restored spool sends again what was
delivered after the snapshot.

With `spool.flush = true` as in the example, KumoMTA waits for storage to
sync both the message and its metadata before acknowledging SMTP delivery.
This can reduce throughput substantially. With the default RocksDB settings,
a machine crash can lose recently accepted mail.
