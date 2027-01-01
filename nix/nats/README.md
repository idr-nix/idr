## NATS and JetStream

For high availability, start the same `events` role on three VMs in the
[service mesh](../mesh/README.md). Checkout publishes `orders.created`.
[JetStream](https://docs.nats.io/learn/topologies/jetstream-in-a-cluster)
stores three copies of each order. Shipping workers share a durable
consumer so another worker can take over an unfinished order.
The [connectivity server](../connectivity/server/README.md) runs
its own NATS instance, separate from application messaging.
The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/events/flake-module.nix
idr.meta.roles.events.eventsId = "aaaaaaaaaaaa";

# nix/role/checkout/flake-module.nix
idr.meta.roles.checkout.checkoutId = "bbbbbbbbbbbb";

# nix/role/shipping/flake-module.nix
idr.meta.roles.shipping.shippingId = "cccccccccccc";
```

```nix
# In the events role
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets."events-${meta.id}".type = "zfs_fs";
  system.services."events-${meta.id}" = {config, ...}: {
    imports = [top.inputs.idr.modules.service.nats];
    idr.mesh.id = meta.eventsId;
    idr.dataDirs.default = {path = "/p1/events-${meta.id}"; requiredMount = true;};
    idr.secrets.provision = {
      sopsFile = ./provision.enc.json;
      key = "password";
      generate.password = {};
    };
    idr.nats = {
      cluster = {
        enable = true;
        psk = {sopsFile = ./events.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      settings = {
        jetstream = true;
        accounts.ORDERS.jetstream = true;
      };
      clients.manager = {
        account = "ORDERS";
        rotation.names = ["provision" "provision-b" "provision-c"];
        users.provision = {
          password = config.idr.secrets.provision;
          permissions = {
            publish = [
              "$JS.API.STREAM.INFO.ORDERS"
              "$JS.API.STREAM.CREATE.ORDERS"
              "$JS.API.CONSUMER.INFO.ORDERS.shipping"
              "$JS.API.CONSUMER.CREATE.ORDERS.shipping"
            ];
            subscribe = ["_INBOX.provision.>"];
          };
        };
      };
      clients.checkout = {
        meshId = top.self.idr.meta.roles.checkout.checkoutId;
        psk = {sopsFile = ./checkout.enc.json; key = "psk"; generate.wireguard.psk = true;};
        account = "ORDERS";
        rotation.names = ["checkout" "checkout-b" "checkout-c"];
        users.checkout = {
          password = {sopsFile = ./checkout.enc.json; key = "password"; generate.password = {};};
          permissions = {
            publish = ["orders.created"];
            subscribe = ["_INBOX.checkout.>"];
          };
        };
      };
      clients.shipping = {
        meshId = top.self.idr.meta.roles.shipping.shippingId;
        psk = {sopsFile = ./shipping.enc.json; key = "psk"; generate.wireguard.psk = true;};
        account = "ORDERS";
        rotation.names = ["shipping" "shipping-b" "shipping-c"];
        users.shipping = {
          password = {sopsFile = ./shipping.enc.json; key = "password"; generate.password = {};};
          permissions = {
            publish = [
              "$JS.API.CONSUMER.INFO.ORDERS.shipping"
              "$JS.API.CONSUMER.MSG.NEXT.ORDERS.shipping"
              "$JS.ACK.ORDERS.shipping.>"
              "$JS.ACK.*.*.ORDERS.shipping.>"
            ];
            subscribe = ["_INBOX.shipping.>"];
          };
        };
      };
      provision.orders = {
        user = config.idr.nats.clients.manager.activeUser;
        password = config.idr.secrets.provision;
        streams.ORDERS.settings = {
          subjects = ["orders.created"];
          storage = "file";
          num_replicas = 3;
          retention = "limits";
          max_bytes = 1073741824;
          discard = "new";
        };
        consumers.ORDERS.shipping.settings.ack_policy = "explicit";
      };
    };
  };
};
```

Each VM needs its own [persistent directory](../systemd/README.md#data-directories-of-modular-services).
All three use the same mesh ID. The cluster forms automatically.
Two servers can elect a JetStream leader. The stream waits for three.
IDR [generates](../secrets/README.md#generate-a-sops-value) the passwords
and [mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk). Keep a separate SOPS file
per application. Each client machine can read its whole file.

### Applications

Import the client's module from any machine running the role.
Checkout here accepts these environment variables. It reads its password
from a file and sets its NATS inbox prefix to match its
[subscription permissions](https://docs.nats.io/learn/security/authorization).

```nix
# In the checkout role
system.services."checkout-${meta.id}" = {config, ...}: let
  events = top.self.nixosConfigurations.events1.config.system.services."events-${top.self.idr.meta.roles.events.id}";
  broker = config.idr.nats-client.checkout;
in {
  imports = [events.idr.nats.clients.checkout.module];
  idr.mesh.id = meta.checkoutId;
  # ... the checkout process
  systemd.service.environment = {
    NATS_URL = "nats://${broker.host}:${toString broker.port}";
    NATS_USER = broker.user;
    NATS_PASSWORD_FILE = broker.password.path;
    NATS_INBOX_PREFIX = "_INBOX.checkout";
  };
};
```

The mesh encrypts the connection and resolves the service name to
ready members. Reconnect by name if a member goes away. The client's
main unit can read the active password and restarts on its change.
For a client that can reload its login and password together, replace
`NATS_USER` and `NATS_PASSWORD_FILE` with a path to a JSON file containing
`user` and `password`. Have its reload command reread this file directly.

```nix
# In the checkout service above, for a client that rereads its file on SIGHUP.
# The role module takes pkgs as an argument.
idr.nats-client.checkout.onChange = "reload";
systemd.service = {
  environment.NATS_CREDENTIALS_FILE = broker.credentials.path;
  serviceConfig.ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
};
```

Connect shipping the same way with `clients.shipping.module`,
`idr.nats-client.shipping`, `meta.shippingId` and `_INBOX.shipping`.

- Checkout publishes with JetStream and waits for a successful
  acknowledgement. Keep the order for retry on failure. Use the same
  `Nats-Msg-Id` for retries within the deduplication window. At 1 GiB the
  example rejects new messages to preserve old ones. There is no age
  limit. Plan to archive orders and free space or raise the limit.
- Shipping binds to the existing [pull consumer](https://docs.nats.io/learn/jetstream/pull-consumers)
  `shipping` on `ORDERS`. Acknowledge each order after processing it.
  Handle redeliveries by order ID. Other applications can read the same
  orders independently with their own consumers.

### Managing streams and consumers

Omit `provision` to manage JetStream entirely from applications or the
NATS CLI. To manage selected resources, declare their native
[JetStream API](https://docs.nats.io/reference/jetstream/api/) settings.
The credentials in `provision.orders` select the account. Set `credentials`
to a secret holding a NATS credentials file or `token` to a token secret
in place of `user` and `password`. For TLS on the local connection, use
`tls.enable`, `tls.caFile` and the certificate's name in `tls.serverName`.
For mutual TLS supply `tls.cert` and `tls.key` as secrets. Set
`tls.handshakeFirst` when the server starts TLS before its greeting.

The attribute names supply the stream and durable consumer names.
Omit fields where you want upstream defaults. Use nanoseconds for API
durations. Choose `mode` per resource, next to `settings`.

| Mode | Action |
|---|---|
| `observe` | Report missing resources and differing settings. |
| `create` (default) | Also create missing resources. |
| `reconcile` | Also update the description and declared metadata. |

Grant the provisioner `$JS.API.STREAM.UPDATE.ORDERS` as well to
reconcile the stream. When declaring more than eight streams in an
account or eight consumers on one stream, allow `$JS.API.STREAM.LIST` or
`$JS.API.CONSUMER.LIST.ORDERS` respectively.

In a managed cluster, one member applies the declarations and checks
them every `provisionInterval` seconds (300 by default). Applications
should retry until their streams and consumers exist. Give each reconciled
resource one writer. Migrate other changes through JetStream before updating
the declaration. Removing an entry leaves the stream, its messages and
the consumer's position in place. NATS still enforces the
[retention policy](https://docs.nats.io/learn/jetstream/retention-policies)
and limits chosen for each stream.

### Server settings and credentials

Use NATS [configuration](https://docs.nats.io/reference/config/)
under `idr.nats.settings`. Select a compatible build with `idr.nats.package`.
Use `idr.nats.port` for the client listener and `idr.nats.cluster.port`
for routes between members, by default 4222 and 6222. Put a secret in
place of a sensitive value. In settings such as `tls.key_file`, NATS
receives its path.

For a client with its own credentials, such as an
[operator-issued](https://docs.nats.io/learn/security/operator-mode)
`.creds` file, declare just `meshId` and `psk`. Its module supplies
the endpoint and mesh access. Set up authentication in `settings`.
For logins under `clients`, omitting `account` selects the global
account. Grant each direction explicitly. An omitted or empty publish
or subscribe list on these logins denies that operation. Set
`idr.nats.allowAnonymous = true;` only for a service that may run
without authentication, including after its last user is removed.

### Login rotation

NATS accepts one password per login. The example reserves three names
per client, all with the permissions of the first. Keep their order
stable and declare only that first user. Deploy once to install the
current and prepared logins. Then run
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
and deploy all servers and clients together. Either side can switch
first. The provisioner follows the same switch through `activeUser`.
The broker accepts the outgoing login for `rotation.retainFor` seconds
(172800 by default) from promotion. Include deployment and client drain
time in that interval. Verify every client can reconnect before the
overlap ends. Keep current credentials when rolling back application code.

For manual rotation, omit `rotation` and set `rotate = null;` on generated
passwords. Also pin generated passwords and tokens in native `settings`
and any JetStream encryption keys. To rotate checkout's password,
deploy the applications and servers together at each step.

1. Add `clients.checkout.users.checkout2` with the same permissions and
   a fresh password. Set `clients.checkout.activeUser = "checkout";`.
   Wait until every member accepts both users.
2. Switch `activeUser` to `"checkout2"`. Check that every checkout instance
   connects successfully as the new user.
3. Remove `users.checkout` and `activeUser`.

For a manual provisioner login, add a second user, switch
`provision.orders` to its credentials, verify a successful check,
then retire the first user.

NATS reloads changes to users, permissions and TLS certificates. A new
secret group or a listener change can require a
[rolling restart](../mesh/README.md#health-checks-and-rolling-restarts).
IDR checks quorum for replicated JetStream resources before restarting
a member. A two-member cluster needs both servers online, so add a third
before a rolling restart. A single replica is unavailable while its
server restarts.

### Cluster membership

Start another VM with the same role and empty storage to add a member.
The mesh generates a [name](../mesh/README.md#named-instances) at first
start and saves it in `/p1/events-<role-id>/instance-name.json`. For a fixed
name, set `idr.mesh.instanceName = "events-4";` in
`system.services."events-${top.self.idr.meta.roles.events.id}"`
on just that machine before starting it. Keep each name unique.

Keep the mesh ID and `settings.cluster.name` (by default the mesh ID)
with the cluster. For custom routes, omit `cluster.enable` and use
NATS's own `settings.cluster`. Manage provisioning from one server
in that case.

Adding capacity leaves the replication factor of existing streams
unchanged. Keep a majority available for JetStream metadata and for
each replicated stream and consumer. To replace a machine, stop its
role and transfer the entire `/p1/events-<role-id>` directory to the replacement
before starting it. Never reuse a name with fresh storage.

For JetStream administration, give a trusted workload access to the
[system account](https://docs.nats.io/learn/security/accounts-and-multitenancy).
For example, add this to the events service and import the `ops` client's
module on the administration machine.

```nix
# nix/role/ops/flake-module.nix
idr.meta.roles.ops.opsId = "dddddddddddd";

# In the events service
idr.nats = {
  settings.system_account = "$SYS";
  settings.accounts."$SYS" = {};
  clients.ops = {
    meshId = top.self.idr.meta.roles.ops.opsId;
    psk = {sopsFile = ./ops.enc.json; key = "psk"; generate.wireguard.psk = true;};
    account = "$SYS";
    rotation.names = ["ops" "ops-b" "ops-c"];
    users.ops = {
      password = {sopsFile = ./ops.enc.json; key = "password"; generate.password = {};};
      permissions = {publish = [">"]; subscribe = [">"];};
    };
  };
};
```

To retire a member permanently, use the NATS CLI from that workload
with the active `ops` login. Replace `NAME` with the member's server name.

1. Add enough capacity for all replicas elsewhere. In the example,
   start a fourth VM before removing one of the three.
2. Run `nats server cluster evacuate NAME`. With `nats server report jetstream`,
   verify the member has zero streams and consumers. Check that all
   remaining replicas are current.
3. Disable the role on the retiring machine. Run
   `nats server cluster peer-remove NAME`. Verify the cluster and data
   before releasing the disk. Removing a peer carrying the only copy of
   a stream or consumer loses messages or delivery progress.

To retire an account that has JetStream enabled, withdraw its resource
declarations, migrate its data and verify the migration. Stop the
servers. On each member remove only the retired name from `accounts`
in `/p1/events-<role-id>/data/.idr-jetstream.json`, leaving the rest intact.
Deploy the configuration without that account before restarting.

### Standalone

To start one server in the mesh, omit `cluster` and create streams with
one replica. For Core NATS alone, omit `jetstream` on the server and
its accounts and omit `provision`.

To run a local Core NATS server outside the mesh, omit the
mesh ID or keep it with `idr.mesh.enable = false`. Give the server and
its trusted clients a private [network namespace](../network/README.md#place-a-service).

```nix
# In the events role, in place of its config above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."local-events-${meta.id}" = {};
  system.services."events-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.nats];
    idr.network.join = "local-events-${meta.id}";
    idr.nats.clients.checkout = {
      rotation.names = ["checkout" "checkout-b" "checkout-c"];
      users.checkout = {
        password = {sopsFile = ./checkout.enc.json; key = "password"; generate.password = {};};
        permissions.publish = ["orders.created"];
      };
    };
  };
  system.services."checkout-${meta.id}" = {
    imports = [config.system.services."events-${meta.id}".idr.nats.clients.checkout.module];
    idr.network.join = "local-events-${meta.id}";
    # ... the checkout process
  };
};
```

Core NATS delivers events to current subscribers. It keeps no backlog.

### Monitoring

The HTTP monitor listens on loopback, on `monitoringPort` (8222).
With [monitoring](../../docs/monitoring.md), the collector scrapes
the Prometheus exporter on `exporterPort` (7777). Default alerts cover
unavailable servers, unhealthy replicas, slow consumers, high connection
counts, JetStream capacity and slow or failed provisioning. Check
`journalctl -u events-<role-id>-provision` for errors applying declarations.
