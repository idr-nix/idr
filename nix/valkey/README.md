## Valkey

A Valkey service runs `valkey-server`. With [Sentinel](#replicas-and-failover),
the service's instances on the [mesh](../mesh/README.md) replicate one
primary and fail over by themselves. A [Valkey Cluster](#valkey-cluster)
spreads the keys over several primaries. A [single server](#a-single-server)
can also run outside the mesh.

A member that waits for a shard assignment or for agreement on a primary is
already active in systemd. It becomes [ready in the mesh](../mesh/README.md#health-checks-and-rolling-restarts)
once it can serve.

### A Valkey service

Enable the same role on three machines, each with its own
[data directory](../systemd/README.md#data-directories-of-modular-services).
Give members a shared PSK and a password for replication. Declare each
application that uses the service as a client. The roles declare their
services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "aaaaaaaaaaaa";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";
```

```nix
# nix/role/orders/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.orders;
  cfg = config.idr.roles.${meta.name};
  shop = top.self.idr.meta.roles.shop;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the orders store";

  config = lib.mkIf cfg.enable {
    disko.devices.zpool.p1.datasets."orders-${meta.id}".type = "zfs_fs";
    # Valkey forks to save its data, which may then need its memory twice.
    boot.kernel.sysctl."vm.overcommit_memory" = 1;

    system.services."orders-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.valkey];
      idr.mesh.id = meta.ordersId;
      idr.mesh.peers.${meta.ordersId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.dataDirs.default = {path = "/p1/orders-${meta.id}"; requiredMount = true;};
      idr.valkey = {
        memberPasswords = [{sopsFile = ./members.enc.json; key = "password"; generate.password = {};}];
        sentinel = {
          enable = true;
          voters = 3;
          monitor.down-after-milliseconds = 5000;
        };
        settings = {
          appendonly = true;
          maxmemory = "4gb";
          maxmemory-policy = "noeviction";
        };
        clients.shop = {
          meshId = shop.shopId;
          psk = {sopsFile = ./shop.enc.json; key = "psk"; generate.wireguard.psk = true;};
          passwords = [{sopsFile = ./shop.enc.json; key = "password"; generate.password = {};}];
        };
      };
    };
  };
}
```

```nix
# nix/machine/db1/configuration.nix, likewise db2 and db3
idr.roles.${top.self.idr.meta.roles.orders.name}.enable = true;
```

Valkey listens on port 6379 and Sentinel on 26379 in the mesh namespace.
The shop reaches the members as the user `shop` with access to every key
and command. Keep the shop's PSK and password in a SOPS file of their own.
The shop's machines read it too. Keep each member's data in
`/p1/orders-<role-id>/data` with its generated name in
`/p1/orders-<role-id>/instance-name.json`.

### Applications

In the application's role, import the client's module from a machine that
runs the Valkey service. The application's user, password and address are
then in `config.idr.valkey-client.<name>`.

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
  orders = top.self.nixosConfigurations.db1.config.system.services."orders-${top.self.idr.meta.roles.orders.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the shop";

  config = lib.mkIf cfg.enable {
    system.services."shop-${meta.id}" = {config, ...}: let
      valkey = config.idr.valkey-client.shop;
    in {
      imports = [
        orders.idr.valkey.clients.shop.module
      ];
      idr.mesh.id = meta.shopId;
      # ... the shop's process
      idr.valkey-client.shop.onChange = "reload";
      systemd.service.serviceConfig.ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      systemd.service.environment = {
        VALKEY_SENTINEL = "${valkey.host}:${toString valkey.sentinel.port}";
        VALKEY_PRIMARY_NAME = valkey.sentinel.primaryName;
        VALKEY_USER = valkey.user;
        VALKEY_PASSWORD_FILE = valkey.password.path;
      };
    };
  };
}
```

Use a Sentinel-aware client that asks for the primary without a password
or as its user. The module makes `orders` the shop's mesh peer with the
same PSK, provides the first password on the shop's machines and lets the
shop's main unit read it. It marks `orders` as a
[mesh dependency](../mesh/README.md#health-checks-and-rolling-restarts) of the shop
by default. Here the shop reads the file again on SIGHUP, and
a new password reloads the unit. For a process that reads it only at
startup, omit `onChange` and `ExecReload`: a new password then restarts the
unit. Other units read it with `valkey.password.group`. The client's name is
the application's key in `idr.valkey-client`: an application that uses
several Valkey services needs a different name in each, such as
`shop-sessions`.

| `idr.valkey-client.<name>` | Value |
|---|---|
| `host` | `<id>.mesh`, the Valkey service's ready instances, or `localhost` for a local client |
| `port`, `tlsPort` | The plaintext and TLS ports, or `null` |
| `sentinel` | With Sentinel, `{port; primaryName;}`, or `null` |
| `cluster` | Whether the service is a Valkey Cluster |
| `user` | The client's name |
| `password` | The first password as a secret, with `path` and `group`, or `null` |

### Local primary proxy

For an application that takes one endpoint, enable a primary proxy in its
client module. This works with a single Valkey server or with Sentinel.
It needs the server's plaintext port and permission to run `ROLE`. The
[mesh](../mesh/README.md) encrypts connections between machines. Valkey
Cluster clients follow redirects and use the client module directly.

```nix
# nix/role/shop/nixos-module.nix, in the shop service, with this
# environment in place of the one above
idr.valkey-client.shop.primaryProxy.enable = true;
systemd.service.environment.REDIS_SOCKET_PATH = valkey.primaryProxy.socketPath;
```

Each instance gets a Unix socket in a private directory shared with its
proxy. For TCP, also set `primaryProxy.port = 6379;` and connect to
`127.0.0.1:6379` or `[::1]:6379`. Only use TCP in a private network
namespace. Everyone in that namespace can reach its loopback listeners.
Give each proxy there a different port.

The proxy logs in upstream as the client. Leave the application's username
and password unset. If it needs a password, set `primaryProxy.localPassword`
to an [IDR secret](../secrets/README.md). Give the application that
password, with the user `default` or no user name. Its first command must
then be `AUTH` or `HELLO` with `AUTH`. The local login is independent of
the server's. The application's `onChange` policy applies to that local
password. For direct access leave the proxy disabled.

With Sentinel the proxy asks the ready Sentinels for the primary and
requires a majority of voters and the configured quorum. It verifies the
server's role before forwarding traffic. Each connection has its own
upstream socket. `primaryProxy.maxConnections` defaults to 256 across the
listeners. On loss of agreement or a primary change, applications must
reconnect and renew subscriptions. The proxy never replays commands.
Messages published during a gap in a subscription can be lost.

Rotate the upstream password with the [overlap](#users-and-passwords)
below. The proxy picks up a new password after verifying it on the
primary. Existing sessions keep their login. The application and proxy
stay running. Removing an old password is different from disconnecting
the sessions that used it.

### A single server

On the mesh omit `sentinel`, `memberPasswords` and the members' PSK.
Use one instance, since several would be independent stores behind the
same name. Connect to `host` and `port` directly.

Outside the mesh, put the server and its client in the same private
[network namespace](../network/README.md). Omit both mesh IDs and the
client PSK. To retain a mesh ID, set `idr.mesh.enable = false` on that
service.

```nix
# nix/role/shop/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
# The role runs both services, in place of the two roles above. Here
# config is the machine's.
idr.network.namespaces."cache-${meta.id}" = {};
system.services."cache-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.valkey];
  idr.network.join = "cache-${meta.id}";
  idr.dataDirs.default.path = "/persist/cache-${meta.id}";
  idr.valkey.clients.shop.passwords = [{sopsFile = ./shop.enc.json; key = "password"; generate.password = {};}];
};
system.services."shop-${meta.id}" = {
  imports = [config.system.services."cache-${meta.id}".idr.valkey.clients.shop.module];
  idr.network.join = "cache-${meta.id}";
  # ... process and client settings from idr.valkey-client.shop
};
```

### Settings

`idr.valkey.settings` are [valkey.conf directives](https://github.com/valkey-io/valkey/blob/9.1.4/valkey.conf)
by name. A value is one argument, a list is one line's arguments, and a list
of lists is one line each; `null` leaves a directive out, and booleans are
`yes` and `no`. A secret in place of an argument, written as in
[`idr.secrets`](../secrets/README.md#secrets-in-module-options), gives its
file's path to `include` and to directives that end in `-file` or `-dir`,
and its content otherwise. The module sets the directives that it relies
on, such as `dir`, `aclfile` and `unixsocket`, and refuses them in
`settings`. A new value applies to the running server, with `CONFIG SET`. A
directive added or removed, and one that Valkey reads only at its start,
such as `databases` or `loadmodule`, restart the server.

A cache keeps no snapshots and evicts the keys that it uses least:

```nix
# nix/role/sessions/nixos-module.nix, in the sessions service
idr.valkey.settings = {
  save = "";
  maxmemory = "2gb";
  maxmemory-policy = "allkeys-lru";
};
```

For TLS on top of the mesh's encryption, give the service a
[mesh certificate](../mesh/README.md#certificates) and point the TLS
directives at it. Applications that import a client's module trust it.
Valkey reads the renewed certificate every 60 seconds.

```nix
# nix/role/orders/nixos-module.nix, in the orders service, written as
# {config, ...}: { ... }
idr.mesh.tls = {
  caSecret = {sopsFile = ./orders-ca.enc.json; key = "passphrase"; generate.random = {};};
  certificates.valkey.names = ["${meta.ordersId}.mesh"];
};
idr.valkey.settings = {
  tls-port = 6380;
  tls-cert-file = config.idr.mesh.tls.certificates.valkey.cert;
  tls-key-file = config.idr.mesh.tls.certificates.valkey.key;
  tls-auth-clients = "no";
};
```

The application connects to `tlsPort` and verifies the certificate with its
trust bundle, `/etc/ssl/certs/ca-certificates.crt`. With Sentinel, the
Sentinels name the primary at its plaintext port, which the mesh encrypts:
TLS serves only connections made straight to `tlsPort`.

To issue the server certificate in the checkout, declare the root and
server in the role's flake module as in [private PKI](../idr/certs/README.md#certificate-authorities).
Use `subjectAltNames.dns = ["${meta.ordersId}.mesh"];` on the server certificate.
Replace the mesh TLS settings above with the following.

```nix
# nix/role/orders/nixos-module.nix, in the orders service
idr.valkey.settings = {
  tls-port = 6380;
  tls-cert-file = top.config.idr.secrets."server-chain-${meta.id}";
  tls-key-file = top.config.idr.secrets."server-${meta.id}";
  tls-auth-clients = "no";
};
```

Give the application the public `trustBundleOf` output, which the orders
role names by its ID. Configure the client library to read the CA file from
its systemd credentials.

```nix
# nix/role/shop/nixos-module.nix, in the shop service
idr.secrets.orders-roots = top.config.idr.secrets."roots-${top.self.idr.meta.roles.orders.id}";
idr.secrets-restarts = [config.idr.secrets.orders-roots.restartTarget];
systemd.service.serviceConfig.LoadCredential = "orders-ca.pem:${config.idr.secrets.orders-roots.path}";
```

### Users and passwords

A client may by default do what Valkey's own default user may: every key,
channel and command. `rules` narrow that, as `ACL SETUSER` takes them.
Sentinel-aware clients check the primary with `ROLE`, which `-@admin` takes
away:

```nix
# nix/role/orders/nixos-module.nix, in the orders service
idr.valkey.clients.shop.rules = ["on" "~orders:*" "&orders:*" "+@all" "-@admin" "+role"];
```

Passwords never enter the store: write a rule with a password as
`#<sha256 hash>`, or give it in `passwords`. Nobody logs in as Valkey's
`default` user, unless a client named `default` configures it; with
`gateways`, it asks for the role alone. For a program without a client
module, declare its rules and passwords in `users`.

A standalone server can start with no clients or with only
[certificate users](#team-access). Leave `passwords` empty for a user
who signs in by certificate. This grants no anonymous access.

IDR omits the standalone server's file of client and user passwords when
all their `passwords` lists are empty. Adding the first password or
removing the last changes the server's group membership and restarts it.
Clients must reconnect. A cache with snapshots and the append-only file
both disabled loses its contents on restart.

For rotating `generate.password` or `generate.random` secrets, Valkey
handles the [overlap](../../docs/key-rotation.md#generated-secrets) for
users, clients and members. Deploy the servers and clients together.

For a manual rotation, append the new password and deploy. Move it to the
front and deploy, then remove the old one and deploy. The machines can
deploy in any order at each step. At least one password remains throughout,
so the server reloads the passwords and rules without a restart. Existing
connections keep their login. To close a user's connections, run
`CLIENT KILL USER <name>`.

```nix
# nix/role/orders/nixos-module.nix, in the orders service
idr.valkey.clients.shop.passwords = [
  {sopsFile = ./manual.enc.json; key = "password";}
  {sopsFile = ./manual.enc.json; key = "password-next";}
];
```

### Team access

People log in through an [ingress](../envoy/README.md#gateways) by a client
certificate from [step-ca](../step-ca/README.md), whose URI names their
groups: Valkey takes `urn:idr:group:analysts` as the user of that name, the
first such name of a user that it has, for a person in several groups. The
ingress passes their TLS through, by its server name, to the primary's
`tls-port`; applications keep the plaintext port on the mesh.

```nix
# nix/role/orders/nixos-module.nix, in the orders service
# Here certificate is top.config.idr.secrets."valkey-${meta.id}".certificate,
# declared in the role's flake-module.nix.
idr.valkey = {
  settings = {
    tls-port = 6380;
    tls-cert-file = certificate.cert;
    tls-key-file = certificate.certKey;
    # People's certificates, from step-ca; applications have none.
    tls-ca-cert-file = "${./ca-root.crt}";
    tls-auth-clients = "optional";
    tls-auth-clients-user = "URI";
  };
  users."urn:idr:group:analysts".rules = ["on" "~orders:*" "+@read"];
  gateways.public = ["valkey.example.com"];
};
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
};
```

[Issue the server's certificate](../idr/certs/README.md) for
`valkey.example.com`, for example through step-ca. The ingress
imports the gateway's module, as for any application. A person connects
with the certificate that step-ca gave them:

```console
$ valkey-cli --tls --sni valkey.example.com -h valkey.example.com -p 443 \
    --cert alice.crt --key alice.key --cacert ca-root.crt
```

### Replicas and failover

Each member runs a Sentinel beside its server. The mesh selects the first
eligible primary once. Sentinels remember members by their mesh DNS names.
Where two copies of the data suffice, `db3` can be a small machine whose
member runs the Sentinel alone, with `idr.valkey.sentinel.arbiter = true`.
It votes in failovers and holds no data. Set `voters` to the number of
Sentinels, including arbiters, and update it when adding or removing a
machine. All voters must agree to start the first primary empty.
Subsequent starts need a majority and at least `monitor.quorum` matching
answers.

The members restart [by turns](../mesh/README.md#health-checks-and-rolling-restarts),
each once the others are ready, for a deployment and for `systemctl restart`.
A stopping primary requests a coordinated failover. If no replica
can take over or the handover times out, it logs the failure and stops. When a
primary's machine fails instead, the Sentinels promote a replica after
`down-after-milliseconds` (30 seconds by default). Replication is
asynchronous: writes that the failed primary acknowledged but had not passed
on are lost; `min-replicas-to-write` in `settings` bounds that. A server
that crashes starts again sooner, still as the primary, with what its files
hold, and its replicas copy that: without `appendonly`, they lose the writes
since its last snapshot. During a failover, `<id>.mesh` may name no instance
for a few seconds.

`sentinel.monitor` sets the primary's parameters, such as `quorum` (2 by
default) and `down-after-milliseconds`, and `sentinel.settings` Sentinel's
own directives, in the forms of `settings`. A change of either restarts the
Sentinels, which keep their state.

To add a member, enable the role on another machine: it joins as a replica.
A member that lost its disk joins in the same way, under a new Sentinel
identity. A replica that starts without data takes part in failovers only
once it holds the primary's. Sentinels remember the members and Sentinels that they have seen,
and need a majority of those for a failover. After disabling the role on a
machine, or after a member rejoins without its old state, run
`SENTINEL RESET valkey` on each remaining member, one at a time, about
30 seconds apart:

```console
# idr-valkey-cli orders-<role-id> --sentinel SENTINEL RESET valkey
```

To give a running service without Sentinel its replicas, enable Sentinel on
its machine, with `initialPrimary`, and on the new ones in one deployment.
Set `initialPrimary = false;` on the new members for this deployment.
The running instance becomes the primary with its data. Switch its
applications to the Sentinels, as above, in the same deployment:
`<id>.mesh` then names the replicas too, which refuse writes.

### Valkey Cluster

A cluster spreads the keys over shards, each a primary and its replicas,
and fails over within a shard by itself. It needs three shards or more, as a
failover needs the votes of a majority of the primaries.

#### Automatic placement

Enable the same role on six VMs with fresh storage. Each VM needs its
own machine ID. The first six members form three shards, each with a
primary and one replica. They wait for all six before taking slots.

```nix
# nix/role/sessions/flake-module.nix
idr.meta.roles.sessions.sessionsId = "cccccccccccc";

# nix/role/sessions/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."sessions-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.valkey];
  idr.mesh.id = meta.sessionsId;
  idr.mesh.peers.${meta.sessionsId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
  idr.dataDirs.default = {path = "/persist/sessions-${meta.id}"; requiredMount = "/persist";};
  idr.valkey = {
    memberPasswords = [{sopsFile = ./members.enc.json; key = "password"; generate.password = {};}];
    cluster = {
      enable = true;
      replicasPerShard = 1;
    };
  };
};
```

Keep `replicasPerShard` fixed. Each shard needs that many replicas plus
its primary, all on distinct machines. The mesh keeps assignments by
persistent instance name in `valkey-shards`. To replace a member, stop
the original and move its data directory, including `instance-name.json`,
to the replacement. A fresh instance gets a new place. If the original's
disk is lost, make sure that its machine cannot start again, and give the
replacement the original's name before it first starts the service: under
a fresh name it is a new member, and enough new members form another shard,
which stays. The name is the one in the groups of `valkey-shards`, apart
from retired shards, that no other member has in its
`/persist/sessions-<role-id>/instance-name.json`. Deploy the replacement with
the role disabled, write the name as root, then enable the role and deploy:

```console
# mkdir -p -m 0700 /persist/sessions-<role-id>
# echo '{"version":1,"state":"<name>"}' | install -m 0600 /dev/stdin /persist/sessions-<role-id>/instance-name.json
```

Give each of several replacements a name of its own. Then forget the former
node, as for a retired one [below](#operating-a-cluster).

For each additional shard, start another complete group of VMs. With
one replica per shard, the seventh VM waits for the eighth. The new
pair joins empty. Once all members agree on the slot map and replication
is healthy, the holder of the `valkey-rebalance` mesh lease moves slots
to the new shard using Valkey's atomic slot migration. It moves one range
at a time and checks the cluster again before continuing. A restart or
failover alone does not start a rebalance.

For custom slot weights, set `idr.valkey.cluster.rebalance = false;`
before adding shards and use the rebalance command below. Wait until
automatic transfers finish before moving slots by hand or retiring a shard.
Once the new shard appears in `valkey-shards`, its `rebalance` field is
present only while transfers are pending. Check from a member host:

```console
# nsenter --target "$(systemctl show -P MainPID sessions-<role-id>.service)" --mount cat /run/idr-mesh/shared/<id>/valkey-shards.json
```

#### Explicit placement

To choose the shards and preferred primaries yourself, set `shards`,
`shard` and `primary` on the members. Keep each shard's members on
different machines and spread the preferred primaries so that losing
one machine leaves a majority.

```nix
# nix/role/sessions/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.sessions;
  cfg = config.idr.roles.${meta.name};
  member = shard: primary: {
    imports = [top.inputs.idr.modules.service.valkey];
    idr.mesh.id = meta.sessionsId;
    # The members' connections to each other: replication and the cluster bus.
    idr.mesh.peers.${meta.sessionsId}.psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
    idr.dataDirs.default = {path = "/p1/sessions-${shard}-${meta.id}"; requiredMount = true;};
    idr.valkey = {
      # ... settings and clients as above
      memberPasswords = [{sopsFile = ./members.enc.json; key = "password"; generate.password = {};}];
      cluster = {
        enable = true;
        shards = {a = 2; b = 2; c = 2;};
        inherit shard primary;
      };
    };
  };
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the sessions store";
    shards = lib.mkOption {
      type = lib.types.attrsOf lib.types.bool;
      description = "This machine's shards, and whether it is their preferred primary.";
    };
  };

  config = lib.mkIf cfg.enable {
    # ... a dataset for each shard, and the sysctl, as above
    system.services = lib.mapAttrs' (shard: primary: lib.nameValuePair "sessions-${shard}-${meta.id}" (member shard primary)) cfg.shards;
  };
}
```

```nix
# nix/machine/db1/configuration.nix
idr.roles.${top.self.idr.meta.roles.sessions.name} = {enable = true; shards = {a = true; c = false;};};
```

Give `db2` the shards `{b = true; a = false;}` and `db3` `{c = true; b = false;}`.
Set `cluster.shards` to the number of members of each shard, including
its primary. Formation waits for all declared members and one preferred
primary per shard. Each primary takes an even share of the 16384 slots
in shard name order, and the shard's other members replicate it.

#### Operating a cluster

Valkey keeps the cluster's state in `nodes.conf` beside the data.
The members restart by turns, and a stopping
primary hands its shard to a replica in sync. When a primary's machine fails,
a replica takes over after `cluster-node-timeout` (15 seconds by default).
A preferred primary takes its role back at its start and at a reload, once it
is in sync. A member that lost its data but kept its `instance-name.json`
joins again as a replica, under a new node ID, and the members forget the
former one.

Applications connect with a cluster client, from `host` and `port`, and
follow its redirects to the members' mesh addresses:

```nix
# nix/role/shop/nixos-module.nix, in the shop service, which imports the
# module of its client in sessions in place of that in orders
systemd.service.environment.VALKEY_CLUSTER = "${valkey.host}:${toString valkey.port}";
```

`idr-valkey-cli <service> --cluster ...` runs [valkey-cli's cluster
manager](https://valkey.io/topics/cluster-tutorial/) in the service's
workload as the members' user, for changes of the shards:

```console
# idr-valkey-cli sessions-a-<role-id> --cluster check <id>.mesh:6379
```

- With explicit placement, add a shard to `shards` with its members and
  deploy. With explicit placement or automatic transfers disabled, move
  slots to the new shard with
  `--cluster rebalance <id>.mesh:6379
  --cluster-use-empty-masters --cluster-use-atomic-slot-migration`.
- To remove a shard, move its slots away with the same command and
  `--cluster-weight <node ID>=0`; its members then replicate other shards.
  Stop the retired members and remove them from the deployment. With
  explicit placement also remove the shard from `shards`. Forget the
  retired nodes with
  `--cluster call <id>.mesh:6379 CLUSTER FORGET <node ID>`.
- When every member of a shard lost its data, restore their data directories
  from snapshots, or give its slots to the other primaries, without its
  keys, with `--cluster fix <id>.mesh:6379`.
- `--cluster import <id>.mesh:6379 --cluster-from <host>:<port>
  --cluster-copy` copies the keys of another Valkey server into the cluster.

### Data and backups

The service keeps its data and, with Sentinel or a cluster, their state in
its data directory. On a machine that resets its root at boot, set
`idr.dataDirs.default` to preserve them. Sentinel deployments and clusters
need this even for a cache. Valkey's defaults apply: snapshots at its save points, no
append-only file. Choose `appendonly` before the first start. To change
it on a running service, pause writes and back up the data first. To
enable it, run `CONFIG SET appendonly yes` and wait for the initial rewrite
to finish successfully in `INFO persistence` before deploying the setting.
To disable it, run `SAVE`, stop the service and move the append-only
directory aside before deploying. Keep writes paused until the deployment
finishes and verify the data before resuming.

Valkey saves a snapshot as it stops, and systemd kills it after two
minutes. Give a large data set without an append-only file more time with
`systemd.service.serviceConfig.TimeoutStopSec` in the service.

[Backups](../backup/README.md) are ZFS snapshots of the dataset that holds
the data directory. Valkey loads the files of a snapshot as after a crash.
Exclude a cache's dataset with `syncoid:sync=false`.

To restore a service without Sentinel, stop it, delete `dump.rdb` and
`appendonlydir` in `/p1/orders-<role-id>/data/`, copy those of
`/p1/orders-<role-id>/.zfs/snapshot/<snapshot>/data/` there with `cp -a`,
which keeps their owner, and start it. With Sentinel, restore on the primary, the
member on which `idr-valkey-cli orders-<role-id> ROLE` answers `master`: stop the
replicas, then the primary, restore its files, start it, and then the
replicas, which copy its data.

### Monitoring

With a [telemetry collector](../telemetry/README.md), the
[default alerts](../telemetry/README.md#alerts) name the machine and
service. The `idr-valkey` group reports an unreachable server or Sentinel,
a failed snapshot, the loss of Sentinel quorum or of all healthy replicas,
and a cluster unable to serve requests.

[Mimir](../mimir/README.md#rules-and-alerts) checks the
`idr-valkey-operations` group on members that hold data. Arbiters run
only Sentinel.

| Alert | Condition | Wait |
|---|---|---|
| `IdrValkeyAofWriteFailed` | The last write to the enabled append-only file failed | 5 min |
| `IdrValkeyAofRewriteFailed` | The last rewrite of the enabled append-only file failed | 5 min |
| `IdrValkeyReplicationLinkDown` | A replica has no working link to its primary, including during a long initial copy | 5 min |
| `IdrValkeyConnectionsRejected` | At least three refused connections in the last ten minutes, or the client limit blocks the exporter itself | 15 min |
| `IdrValkeyMemoryHigh` | A primary or standalone server with `noeviction` uses over 85% of its configured `maxmemory` | 15 min |
| `IdrValkeyOutOfMemory` | At least three `OOM` errors in the last ten minutes | 15 min |

The wait starts when the condition holds. The memory calculation
excludes buffers that Valkey leaves out of its limit. Normal cache
evictions raise no alert. Valkey first reports the `OOM` counter after
an error, so the alert counts increases from that first reading.

When all slots are taken, Valkey also refuses `idr-valkey-cli`.
Free a connection at a client first. For the example above, check
`idr-valkey-cli orders-<role-id> INFO clients` for the count and limit and
`INFO stats` for rejected connections. Use `INFO persistence`,
`INFO replication` and `INFO memory` for the other alerts.

If you change `exporter.flags.namespace`, use the same value on all
machines that report the same source to one tenant.

### Administration

Install `idr-valkey-cli` in the role:

```nix
# nix/role/orders/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-valkey-cli];
```

On a machine that runs the service, `idr-valkey-cli <service> ...` runs
`valkey-cli` as root with the given arguments, as the service's local
administrator; `--sentinel` connects to its Sentinel instead:

```console
# idr-valkey-cli orders-<role-id> INFO replication
# idr-valkey-cli orders-<role-id> --sentinel SENTINEL PRIMARY valkey
# idr-valkey-cli orders-<role-id> --sentinel SENTINEL FAILOVER valkey COORDINATED
```

The last moves the primary to a replica without losing writes. A new
package of the same Valkey series restarts the members by turns; for a new
series, follow Valkey's upgrade notes, as a newer server's files do not load
in an older one. An instance is ready once it has loaded its data and, as a
replica, follows its primary and can take over from it.
