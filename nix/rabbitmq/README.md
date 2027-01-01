## RabbitMQ

Run [RabbitMQ](https://www.rabbitmq.com/docs) as a cluster on the
[service mesh](../mesh/README.md) or as a [single broker](#a-single-broker).
Applications connect over AMQP, each as a user of its own. The module declares users,
vhosts, permissions and topology from the configuration, and passes every
other setting to RabbitMQ in its own format. The [Nix examples](checks/examples.nix)
below also run in the module's checks.

### A cluster

Enable the same `rabbitmq` role on three VMs so one can stop while the
others serve the `orders` application. Give each VM its own network address
and disk with a `p1/rabbitmq-<role-id>` dataset. IDR [generates](../secrets/README.md#generate-a-sops-value)
the shared Erlang cookie and the members' PSK in separate SOPS files.
Only the client's file, containing its PSK and password, goes to the
application machines. The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/rabbitmq/flake-module.nix
idr.meta.roles.rabbitmq.rabbitmqId = "aaaaaaaaaaaa";

# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "bbbbbbbbbbbb";
```

```nix
# nix/role/rabbitmq/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.rabbitmq;
  cfg = config.idr.roles.${meta.name};
  meshId = meta.rabbitmqId;
  inherit (top.self.idr.meta.roles.orders) ordersId;
  secret = key: {
    sopsFile =
      if key == "cookie" then ./cookie.enc.json
      else if key == "members-psk" then ./members.enc.json
      else if key == "ca" then ./ca.enc.json
      else ./orders.enc.json;
    inherit key;
  } // (if lib.hasSuffix "-psk" key then {generate.wireguard.psk = true;}
        else {generate.random = {}; rotate = if lib.elem key ["cookie" "ca"] then {} else null;});
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the RabbitMQ broker";

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets."rabbitmq-${meta.id}".type = "zfs_fs";
    environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-rabbitmq];

    system.services."rabbitmq-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.rabbitmq];
      idr.mesh.id = meshId;
      idr.dataDirs.default = {
        path = "/p1/rabbitmq-${meta.id}";
        requiredMount = true;
      };

  {{#include checks/examples.nix:broker}}
  {{#include checks/examples.nix:cluster}}
    };
  };
}
```

```nix
# nix/machine/rabbitmq-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.rabbitmq.name}.enable = true;
```

Each VM generates its own
[instance name](../mesh/README.md#named-instances) on first start.
The node is `rabbit@<instanceName>`. Its name and RabbitMQ data live in
`idr.dataDirs.default.path`, here `/p1/rabbitmq-<role-id>/instance-name.json` and
`/p1/rabbitmq-<role-id>/data`. Keep them together when moving or restoring a disk.
Without a persistent data directory a machine that resets its root at
boot loses its data.
[Service data directories](../systemd/README.md#data-directories-of-modular-services)

RabbitMQ has only what is declared: no `guest` user and no `/` vhost. A
client's `permissions` declare the vhosts that they name; `vhosts` declares
further ones and gives a vhost attributes, such as `description`. A
permission's fields default to `^$`, nothing. RabbitMQ creates a user with
the client's name and `tags`. Further attributes, such as `limits`, go into
the user's definition. The broker opens its AMQP listeners to
each client, and its stream listeners with the `rabbitmq_stream` plugin; open
other ports to a peer in its `idr.mesh.peers.<id>.inbound`.

### Applications

The application's service imports the client's module from the broker's
configuration. It peers the service with the broker, gives it the password
as its secret `rabbitmq-orders`, and sets `idr.rabbitmq-client.orders`: the
broker's `host` and `port`, `tlsPort` with TLS, the `user` and the
`password`.

```nix
# nix/role/orders/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.orders;
  cfg = config.idr.roles.${meta.name};
  broker = top.self.nixosConfigurations.rabbitmq-1.config.system.services."rabbitmq-${top.self.idr.meta.roles.rabbitmq.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the orders application";

  config = lib.mkIf cfg.enable {
    system.services."orders-${meta.id}" = {config, ...}: let
      amqp = config.idr.rabbitmq-client.orders;
    in {
      imports = [
        broker.idr.rabbitmq.clients.orders.module
      ];
      idr.mesh.id = meta.ordersId;

      process.argv = [(lib.getExe pkgs.orders)];
  {{#include checks/examples.nix:application}}
    };
  };
}
```

The application reads `$CREDENTIALS_DIRECTORY/amqp-url`. Take the module
from any machine that runs the broker. The service restarts
when the password changes. The broker's name resolves to its members that
accept connections. When a member stops or fails, the application reconnects
and reaches another one. Use quorum queues and publisher confirms for
messages that must outlive a member.

### A single broker

For a single broker on the mesh, omit `cluster.enable` and the members'
PSK. Outside the mesh, put the broker and trusted applications in the
same private [network namespace](../network/README.md#place-a-service).
Omit the mesh ID or keep it with `idr.mesh.enable = false`. Omit
`meshId` and `psk` on the client. Its imported module supplies
`localhost` and its password.

```nix
# In the rabbitmq role on a machine with /persist, in place of its config above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."local-queue-${meta.id}" = {};
  system.services."rabbitmq-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.rabbitmq];
    idr.network.join = "local-queue-${meta.id}";
    idr.dataDirs.default = {path = "/persist/rabbitmq-${meta.id}"; requiredMount = "/persist";};
    idr.rabbitmq = {
      cookie = {sopsFile = ./cookie.enc.json; key = "cookie"; generate.random = {};};
      clients.orders = {
        password = {sopsFile = ./orders.enc.json; key = "orders-password"; generate.random = {}; rotate = null;};
        permissions.orders.read = "^orders\\.";
      };
    };
  };
  system.services."orders-${meta.id}" = let
    broker = config.system.services."rabbitmq-${meta.id}";
  in {config, ...}: {
    imports = [broker.idr.rabbitmq.clients.orders.module];
    idr.network.join = "local-queue-${meta.id}";
    # The application process and AMQP credentials as above.
  };
};
```

The local node is `rabbit@localhost`. Keep the same network mode with its
data directory. RabbitMQ stores messages under the node name.

### Cluster membership

The mesh records the first broker's instance name in etcd as the
[shared value](../mesh/README.md#shared-values) `rabbitmq-bootstrap`, even
for a single broker on the mesh. Keep that record for the life of the cluster.
Start the VMs together or separately. If an existing broker has no such
record, deploy it first with clustering enabled and wait until it accepts
connections before starting the other VMs.

Fresh VMs join a running member. If all members are down, fresh VMs wait
for one to return. Returning members recover their membership from disk
once a majority is back.

During bootstrap or recovery, a deployment can finish while a member waits
for its peers. Its units are active, and it receives clients once it can
serve. See
[rolling deployments](../mesh/README.md#health-checks-and-rolling-restarts)
for the readiness requirements. Check `idr-mesh status` and
`systemctl status rabbitmq-<role-id>-definitions` once the others run.

To grow the cluster, start another VM with an empty disk. Existing members
keep running. Quorum queues grow back to three replicas. By default a
fresh member adds a replica of every existing stream when it joins.
Budget space for a copy of each stream on the new member. Returning
members keep their previous assignments.

For manual placement, set `idr.rabbitmq.cluster.growStreams = false;`
in the broker role before adding members. To add replicas by hand, list
the node names on any member and use the new node's name.

```console
# idr-rabbitmq rabbitmq-<role-id> rabbitmqctl cluster_status
# idr-rabbitmq rabbitmq-<role-id> rabbitmq-streams grow rabbit@<new-instance-name> all
```

Stopping a VM leaves it in the cluster. To retire it, stop the VM permanently
and run the following on a remaining member while the cluster has quorum.
Use the retired node's name from `cluster_status`.

```console
# idr-rabbitmq rabbitmq-<role-id> rabbitmqctl forget_cluster_node rabbit@<retired-instance-name>
```

To replace a lost VM, retire the lost node and start a fresh VM.

### Declarations

`vhosts` and the clients are the common objects. Everything else is in
`definitions`, in RabbitMQ's own format, as `rabbitmqctl export_definitions`
writes it, by kind: `queues`, `exchanges`, `bindings`, `policies`,
`parameters`, `global_parameters`, `topic_permissions`, and also `users`,
`vhosts` and `permissions`.

```nix
# nix/role/archive/flake-module.nix
idr.meta.roles.archive.archiveId = "cccccccccccc";

# nix/role/rabbitmq/nixos-module.nix, in the rabbitmq service
imports = [
  top.inputs.idr.modules.service.rabbitmq
  ({config, ...}: let
    inherit (top.self.idr.meta.roles.archive) archiveId;
    secret = key: {sopsFile = ./archive.enc.json; inherit key;}
      // lib.optionalAttrs (key == "archive-psk") {generate.wireguard.psk = true;};
  in {
{{#include checks/examples.nix:declarations}}
  })
];
```

The shovel moves the messages of `orders.audit` to the broker of the
`archive` role, which has this broker as its client `orders`, with the same
PSK and password. The operator policy `limits` caps every queue of `orders`
at 1 GiB, over the applications' own policies: of two limits, the lower
applies. A broker outside the mesh is reached through an
[egress](../envoy/README.md#gateways).

Entries merge by RabbitMQ's identity, such as a queue's vhost and name.
Bindings stay separate unless they share an explicit `_id`, such as
`"audit"` above. RabbitMQ receives the binding without `_id`. A secret can
stand for any value, such as `dest-uri` or a user's `password`. Every member
applies the declarations after it starts and whenever they change, without
a restart. A declaration that RabbitMQ refuses fails the deployment and
leaves the broker running. Imports can apply
partially. A corrected deployment cleans up managed objects from the failed
import.

A user, permission, topic permission, policy, parameter or global parameter
that leaves the configuration is removed; objects made by hand are left
alone. Vhosts, exchanges, queues and bindings stay, as they hold or route
messages. An exchange or queue that exists also keeps its type, durability
and arguments when its declaration changes: set limits with `policies`.
`idr-rabbitmq` removes a vhost, with all that it holds, or a queue,
with its bindings, by `rabbitmqctl delete_vhost` or `delete_queue`. An
exchange or a binding alone has no such command: an application removes it
over AMQP, or the management plugin's UI or HTTP API does.

### Client password rotation

RabbitMQ accepts one password per user. For an application that can change
its login, reserve three names. For an existing client, put its current
login first and keep its SOPS file and field.

```nix
# In the rabbitmq service, in place of the orders password above
idr.rabbitmq.clients.orders = {
  password = {
    sopsFile = ./orders.enc.json;
    key = "orders-password";
    generate.random = {};
  };
  rotation = {
    names = ["orders" "orders-b" "orders-c"];
    retainFor = 172800;
  };
};
```

Deploy all members and clients once to prepare the second login. For every
ordinary [rotation](../../docs/key-rotation.md#generated-secrets) thereafter,
deploy in either order within 24 hours. The broker accepts the current and
prepared logins and retains the outgoing one for `retainFor` seconds from
promotion. All share the client's permissions, tags and limits. Keep the
names and their order stable. To roll back an application after expiry,
keep the current credential file. To add a removed client again, use `idr-rotate-keys --only 'path/to/file.enc.json#key' --force`
to replace its current and prepared credentials first. RabbitMQ keeps
the removed generation disabled.

The client restarts by default. If it can reload both values, read `user`
and `password` from the JSON file below on every reload. Configure the
application's reload command and read that path directly. A systemd
credential snapshot only updates on restart.

```nix
# In the application service, alongside the client module import
idr.rabbitmq-client.orders.onChange = "reload";
process.argv = [
  (lib.getExe pkgs.orders)
  "--credentials" config.idr.rabbitmq-client.orders.credentials.path
];
```

For fixed identities, username-specific policy or explicit topic
permissions, keep manual selection. Give the client a second login ahead
of time. Both logins inherit the client's permissions, tags and limits.
The application always imports the same module.

```nix
# In the broker's idr.rabbitmq.clients.orders
activeUser = "orders";
password = secret "orders-password";
otherPasswords.orders-next = secret "orders-next-password";
```

Set `activeUser = "orders-next";` and deploy. Either machine can deploy first.
Once all applications have switched, replace the inactive user's password
to prepare the next rotation. Switch back by setting `activeUser = "orders";`.
After that deployment, you can remove the additional login. Changing an
active password in place interrupts reconnects until both sides have the
same value.

### Cluster cookie rotation

With a rotating `generate.password` or `generate.random` secret for
the cluster cookie, RabbitMQ gets the
[previous value](../../docs/key-rotation.md#generated-secrets)
automatically. Deploy all members together.

To rotate a manually supplied cluster cookie, deploy both values
together on every member.

```nix
# In the broker's idr.rabbitmq
cookie = {sopsFile = ./cookie.enc.json; key = "new";};
previousCookie = {sopsFile = ./cookie.enc.json; key = "cookie";};
```

Members keep using the previous cookie, even across restarts, until all
are online with the new one. After they switch, remove `previousCookie`
in a later deployment, before you add or replace a member: a fresh member
cannot join while it is declared. One that already waits to join also needs
`systemctl restart rabbitmq-<role-id>.service` after that deployment.

### Settings and plugins

`settings` is `rabbitmq.conf`, by dotted key. `advancedConfig` is
`advanced.config`, in Erlang terms, for what `rabbitmq.conf` cannot express.

```nix
# nix/role/rabbitmq/nixos-module.nix, in the rabbitmq service
idr.rabbitmq = {
  plugins = ["rabbitmq_prometheus"];
  settings = {
    "vm_memory_high_watermark.absolute" = "2GiB";
    "log.console.level" = "warning";
  };
};
```

With `rabbitmq_prometheus`, the local [telemetry collector](../telemetry/README.md)
scrapes the plugin's unauthenticated HTTP listener inside the workload,
by default `/metrics` on port 15692. It follows `prometheus.path` and the
`prometheus.tcp.*` listener settings. For a TLS-only listener, set
`format = "prometheus";`, `tcp.tls` and `tcp.port` under
`idr.telemetry.metrics.rabbitmq`.

One member hitting a memory or disk alarm can block publishers across
the cluster. With [Mimir rules](../mimir/README.md#rules-and-alerts),
the [defaults](../telemetry/README.md#alerts) in `idr-rabbitmq` warn
after five minutes at these levels. Each alert names the machine and
broker and follows the limits that member reports.

| Alert | Condition |
|---|---|
| `IdrRabbitmqMemoryHigh` | Resident memory reaches 90% of the memory high watermark |
| `IdrRabbitmqDiskSpaceLow` | Free disk space falls to 120% of the configured minimum or less |
| `IdrRabbitmqFileDescriptorsHigh` | At least 85% of file descriptors are in use |
| `IdrRabbitmqErlangPortsHigh` | Sockets and other I/O use at least 85% of Erlang VM ports |
| `IdrRabbitmqErlangProcessesHigh` | At least 85% of Erlang process slots are in use |

For example, with `"disk_free_limit.absolute" = "5GiB";`, the disk
alert starts its wait at 6 GiB free. Each rule needs a positive limit
and the corresponding usage or free-space metric.

The module sets a few settings by default, which `null` removes: an empty
definitions file at boot, which keeps RabbitMQ from creating `guest` and `/`;
quorum queues that regain three replicas; stream replication over IPv6; and,
with `rabbitmq_stream`, each member's mesh DNS name as the host that stream
clients connect to. A secret in `settings` becomes its content, or its path
under a key whose last part ends in `file`. Plugins that the package lacks
come from `pluginDirs`. The management UI is the plugin
`rabbitmq_management` on port 15672, for a peer such as an
[Envoy ingress](../envoy/README.md).

### TLS

The mesh issues the broker's certificate, which the clients' modules trust.

```nix
# In the rabbitmq service
{{#include checks/examples.nix:tls}}
```

An application connects to `amqps://...@${amqp.host}:${toString amqp.tlsPort}/orders`
and verifies the broker with its workload's certificates,
`/etc/ssl/certs/ca-certificates.crt`. A renewed certificate applies to new
connections when the members reload. With `"listeners.tcp" = "none"`, the
broker accepts TLS only.

### Team access

People reach the broker through an [ingress](../envoy/README.md#gateways):
AMQP with TLS, which the ingress ends, and the management UI. They log in
with an access token of the [identity provider](../authelia/README.md),
whose groups RabbitMQ maps to permissions; applications keep their users
and passwords, which RabbitMQ checks first.

```nix
# nix/role/rabbitmq/nixos-module.nix, in the rabbitmq service, with any other plugins in the same list
idr.rabbitmq = {
  plugins = ["rabbitmq_management" "rabbitmq_auth_backend_oauth2"];
  settings = {
    "auth_backends.1" = "rabbit_auth_backend_internal";
    "auth_backends.2" = "rabbit_auth_backend_oauth2";
    "auth_oauth2.resource_server_id" = "rabbitmq";
    "auth_oauth2.issuer" = "https://auth.example.com";
    "auth_oauth2.preferred_username_claims.1" = "preferred_username";
    # A group is a scope, which an alias turns into permissions.
    "auth_oauth2.additional_scopes_key" = "groups";
    "auth_oauth2.scope_aliases.mq-readers" = "rabbitmq.tag:monitoring rabbitmq.read:orders/*";
    "management.oauth_enabled" = true;
    "management.oauth_client_id" = "rabbitmq";
    "management.oauth_provider_url" = "https://auth.example.com";
    "management.oauth_scopes" = "openid profile groups";
  };
  gateways.public.amqp = true;
  gateways.public.management = ["mq.example.com"];
};
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
  # The role declares mq.example.com's certificate in its flake-module.nix.
  ingress.certificates = [top.config.idr.secrets."mq-${meta.id}".certificate];
};
# The provider's keys, behind the same ingress.
idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
```

Enable either route independently. The ingress also lets the broker reach
its HTTPS port, for the provider's keys:

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.rabbitmq.rabbitmqId}.inbound.https = {proto = "tcp"; port = 443;};
```

For AMQP, the ingress publishes port
5671 and has a listener `amqps` with the TLS inspector and a server-name
matcher, as its `https` listener in
[Envoy's example](../envoy/README.md#example-an-ingress-for-a-public-status-page).
Authelia's client `rabbitmq` is public, with the audience
`rabbitmq`, `requested_audience_mode = "implicit"`, JWT access tokens and a
claims policy that puts `groups` and
`preferred_username` in them; its redirect URIs are the UI's
`https://mq.example.com/js/oidc-oauth/login-callback.html` and
`http://127.0.0.1:18581/callback`, where `idr-oidc-login` takes a token for
programs:

```console
$ TOKEN=$(idr-oidc-login --issuer https://auth.example.com --client-id rabbitmq --scope groups --json | jq -r .access_token)
$ curl -H "Authorization: Bearer $TOKEN" https://mq.example.com/api/queues/orders
```

An AMQP client logs in with the token as its password, under any user
name, at `amqps://mq.example.com/orders`. Once the token expires, the
connection's operations fail until the client sends a new one with
`update-secret`, or connects again.

### Operation

`idr-rabbitmq <service> <program> [arguments]` runs `rabbitmqctl`,
`rabbitmq-diagnostics`, `rabbitmq-queues`, `rabbitmq-streams`,
`rabbitmq-upgrade` or `rabbitmq-plugins` as root for the broker of a service
on the machine:

```console
# idr-rabbitmq rabbitmq-<role-id> rabbitmqctl cluster_status
# idr-rabbitmq rabbitmq-<role-id> rabbitmq-queues quorum_status orders.jobs --vhost orders
```

| Change | Effect |
|---|---|
| `settings`, `advancedConfig`, `plugins`, `pluginDirs`, `package`, a secret in `settings` | The members restart one at a time. |
| Clients, `vhosts`, `definitions` and their secrets | Every member applies them; none restarts. |
| New VM with the same cluster role | Joins a running member. Existing members keep running. |
| `cookie`, `previousCookie` | The members switch together by reload. |

A member [restarts](../mesh/README.md#health-checks-and-rolling-restarts)
once the others are ready, takes no new connections, hands its queues'
leaders to the others and stops. Before stopping, the mesh runs
`rabbitmq-upgrade await_online_quorum_plus_one`. If stopping would cost
quorum, the restart is canceled. Allow for every member's turn in
`idr.mesh.rolling.admissionTimeoutSeconds`, 480 by default, and in the
machines' `activationTimeout`. A member that is down and was never brought
back still counts for the cluster's quorum, but not for these turns: bring it
back, or replace it as above, before a deployment that restarts the others.

A new version of RabbitMQ rolls through the members like any restart. Once
the last member runs it, the members enable its feature flags, which the next
version requires. Upgrade by the steps that
[RabbitMQ supports](https://www.rabbitmq.com/docs/upgrade); downgrades are
not supported.

The declarations are in the configuration. On ZFS, the
[backups](../backup/README.md) keep snapshots of the data directory, from
which a single broker can be restored. A member of a cluster is not restored
from a snapshot: replace it as above, and it receives the replicas of quorum
queues and streams from the others.
