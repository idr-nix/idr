## Mail gateways

A mail gateway runs [KumoMTA](https://kumomta.com) as a workload on the
[IDR service mesh](../mesh/README.md). Applications on the mesh submit their
mail to it over SMTP, without credentials or TLS: the mesh encrypts the
connection, and the gateway knows each application by its mesh address. The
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
addresses' PTR records give the name back.

```nix
# nix/role/mail/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  inherit (lib.importJSON ./meta.json) id;
  roleName = "mail-${id}";
  cfg = config.idr.roles.${roleName};
  billingId = (lib.importJSON ../billing/meta.json).id;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${roleName} = {
    enable = lib.mkEnableOption "the mail gateway";
    hostname = lib.mkOption {
      type = lib.types.str;
      example = "mx1.example.com";
      description = "Name of this machine's public addresses, which their PTR records give.";
    };
  };

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets.mail.type = "zfs_fs";
    environment.systemPackages = [
      top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-kumomta
    ];

    system.services.mail = {
      imports = [top.inputs.idr.modules.service.kumomta];
      idr.mesh.id = id;
      idr.dataDirs.default = {
        path = "/p1/mail";
        mount = true;
      };

      idr.kumomta = {
        inherit (cfg) hostname;
        spool.flush = true;
        clients.billing = {
          meshId = billingId;
          psk = {sopsFile = ./billing-psk.enc.json; key = "psk";};
          senders = ["example.com"];
        };
        dkim.domain."example.com" = {
          selector = "s1";
          filename = {sopsFile = ./dkim.enc.json; key = "example.com-s1";};
        };
      };
    };
  };
}
```

Each gateway machine enables the role with its name:
`idr.roles."mail-<id>" = {enable = true; hostname = "mx1.example.com";};`.

The gateway makes each client its mesh peer and opens its SMTP port to it. A
client may use the domains and addresses of its `senders` as envelope sender
and in the From header; `"*"` allows any, as for a mailing list that keeps
its authors' addresses, but the gateway signs only mail whose From the other
entries list. The gateway refuses its other mail with a temporary error,
which a client deployed with a new sender before the gateway retries. Mail
with a null envelope sender passes when its From does. The client's name is
its tenant in KumoMTA's queues and logs.

The gateway signs the mail of its clients whose From domain has an entry under
`dkim.domain`, with an RSA key in PEM format, or an Ed25519 key with
`algo = "ed25519"`. Keep the PSK in a SOPS file of its own, as the client's
machine reads it too; list machines of other projects in its
`recipientMachines`.

The gateway reaches the internet on ports 25 and 443, for MTA-STS policies;
setting `idr.mesh.internet.allow` replaces both. Its spool and logs live on
the `p1/mail` dataset, in `/p1/mail/data`. Without `idr.dataDirs.default`, IDR keeps
`/var/lib/private/kumomta-mail` across root resets with Impermanence.
The gateway keeps the logs' completed segments for `logRetentionDays`, 30 by
default.

### Applications

An application's service imports the module that the gateway offers for its
client, from a machine that runs the gateway. It finds the gateway in
`idr.kumomta-client.<name>`:

```nix
# nix/role/billing/nixos-module.nix
top: {config, lib, ...}: let
  inherit (lib.importJSON ./meta.json) id;
  roleName = "billing-${id}";
  cfg = config.idr.roles.${roleName};
  mail = top.self.nixosConfigurations.mail-1.config.system.services.mail.idr.kumomta.clients.billing;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${roleName}.enable = lib.mkEnableOption "the billing application";

  config = lib.mkIf cfg.enable {
    system.services.billing = {config, ...}: {
      imports = [
        top.inputs.idr.modules.service.mesh
        mail.module
      ];
      idr.mesh.id = id;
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
# nix/role/mail/nixos-module.nix, in system.services.mail
idr.mesh.publish = [{proto = "tcp"; port = 25;}];
idr.kumomta = {
  clients.billing.receive = {
    domains = ["billing.example.com" "*.billing.example.com"];
    port = 2525;
  };
  listener = {
    tls_certificate = top.config.idr.certs."tls-${id}".cert;
    tls_private_key = top.config.idr.certs."tls-${id}".certKey;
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
[project's certificates](../certs/README.md#use-a-certificate) for those names,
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
# nix/role/mail/nixos-module.nix, in system.services.mail
idr.mesh.internet.allow = [{proto = "tcp"; port = 587;}];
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
      url = 'http://${billingId}.mesh:8080/mail-events',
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
# nix/role/billing/nixos-module.nix, in system.services.billing
idr.mesh.peers.${(lib.importJSON ../mail/meta.json).id}.inbound = [{proto = "tcp"; port = 8080;}];
```

All mail goes to the provider on port 587 with SMTP AUTH, except the mail of
received domains, which still goes to their clients. billing gets the
records of its mail, as its reception, deliveries and failures, and opens
port 8080 to the gateway for them. Without the `should_enqueue_log_record`
handler, the hook would take the records of all the gateway's mail.

`policy` is Lua in the terms of KumoMTA's documentation, with `kumo` at hand;
the option's description tells how its handlers and IDR's follow each other.
kumod's mail routing and `kumo.dns` resolve names on the internet only, so
give a smart host on the mesh by its address; Lua's HTTP clients, as the log
hook's, also resolve names on the mesh.

With `tsa.enable`, KumoMTA's
[traffic shaping automation](https://docs.kumomta.com/userguide/trafficshaping/automation/)
daemon runs in the workload, and the `automation` rules of the shaping data
take effect. Set `idr.dataDirs.tsa.path` to give its database a separate
directory. Otherwise IDR keeps the database across root resets with Impermanence.

A change of `policy`, `spool`, `logs`, `listener.max_connections` or
`require_proxy_protocol`, `tsa.enable` or the package restarts kumod, and so
does a secret added to the configuration or removed from it. Any other
change reloads it, and new connections, messages and queues follow. kumod
finishes its sessions as it stops, and a single instance refuses connections
for the seconds of a restart.

### Replicas

Enable the role on several machines, or declare the service under several
names on one, with rolling restarts:

```nix
# nix/role/mail/nixos-module.nix, in system.services.mail
idr.mesh.rolling.enable = true;
```

To grow, deploy the same machine configuration to another VM with its own
network address and fresh persistent storage. The mesh generates a name on
first start and advertises the instance to applications once it is ready.
A deployment restarts instances by turns. Each has its own spool and
throttles. Queued mail stays on the disk of the instance that accepted it.

With [Ceph](../ceph/README.md), give each VM its own RBD image as the
persistent disk holding `/p1/mail`. To replace a failed VM, ensure it can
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
that machine:

```nix
# nix/machine/mail-2/configuration.nix
system.services.mail.idr.kumomta.policy = ''
  kumo.on('smtp_server_connection_accepted', function()
    kumo.reject(421, '4.3.2 this instance retires, try another')
  end)
'';
```

Applications retry, and reach another instance in time. Once
`idr-kumomta mail queue-summary` shows nothing queued there, disable the role
on the machine and remove these lines. Mail that a remote site keeps deferring
stays queued until its `max_age`, a week by default;
`idr-kumomta mail bounce --everything --reason retired` gives it up sooner.

### DNS records

For each gateway machine, its public name, `hostname`, resolves to each of the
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

### Operation

The role installs `idr-kumomta`, which runs KumoMTA's
[`kcli`](https://docs.kumomta.com/reference/kcli/) against a gateway on the
machine, by the name of its service. Run it as root:

```console
# idr-kumomta mail queue-summary
# idr-kumomta mail bounce --domain example.org --reason "domain retired"
```

kumod writes its logs as zstd-compressed JSON lines, a file per segment, in
the `logs` directory of its data, as `/p1/mail/data/logs`; read them with
`zstdcat`.

To rotate a DKIM key, publish the new selector's record, deploy the new
`selector` and `filename`, and remove the old record a few days after the
queues have emptied. Renewed certificates and changed passwords apply with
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
