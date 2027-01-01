## Service mesh

For a cluster of [host members](../etcd/README.md), give the mesh agent
their [exported endpoints](../etcd/etcd-proxy/README.md#the-meshs-own-cluster).
IDR then runs the agent and a proxy for each cluster in private namespaces.

```nix
top: {config, ...}: let
  host = top.self.nixosConfigurations.alpha.config;
  member = host.system.services."store-${top.self.idr.meta.roles.store.id}".idr.etcd;
in {
  imports = [top.inputs.idr.modules.nixos.mesh];
  idr.mesh = {
    enable = true;
    etcd.main = {
      ipv6Prefix = "fd5a:1c3e:9b27";
      endpoints.alpha = member.clients.beta.endpoint;
      username = "mesh-${config.networking.hostName}";
      password = {
        sopsFile = ./mesh-etcd.enc.json;
        key = "password";
        generate.password = {};
      };
    };
  };
}
```

On the member's own machine use `member.localEndpoint`. For clients with
changing addresses see [machine connectivity](../connectivity/README.md).
If all clusters use the [local HTTPS proxy](../etcd/README.md#local-proxy),
configure `endpoint = "http://main.etcd.internal:1023";` in place of
`endpoints`. The password and peer PSKs accept a
[secret reference or source](../secrets/README.md#secrets-in-module-options).

Keep each machine's password in a SOPS file of its own: the RBAC machines read
it and become recipients of the file. List RBAC machines of other projects in
the password's `recipientMachines`. A password passed as a reference stays
local, so also set that user's `password` on the RBAC machines. For a
SOPS source reserve the second login `<username>.idr-previous`. The RBAC
controller gives it the same permissions during password rotation.

To change the password, see [mesh operations](../../docs/mesh-operations.md#rotate-a-mesh-agents-etcd-password).
Registration proofs are required by default. Before upgrading a mesh without
proofs, follow the [migration steps](../../docs/mesh-operations.md#withdraw-a-machines-registrations).
Use a separate login and password for each group of machines that may
have to lose access together.
On the RBAC controller, derive the etcd [users and roles](../etcd/README.md#users-and-roles).
By default a workload change requires deploying the controller with the
new permissions. Use [signed access](#signed-access) to let enrolled
machines update their own permissions during deployment.

```nix
idr.etcd.clusters.main.rbac = lib.mkMerge [
  {...}
  (top.idr-lib.meshRbac "main" top.self.nixosConfigurations)
];
```

Leave `publicAddresses` empty (the default) to discover publicly routable
addresses on the uplink. With [machine connectivity](../connectivity/README.md),
`idr.mesh.publicAddresses` also supplies the default for
`idr.connectivity.publicAddresses`. If you forward ports, include the
connectivity listener (UDP 61009 by default) alongside the mesh UDP range.
With machine connectivity, replicas on one machine reach each other over
WireGuard on loopback, even if the router cannot forward back to the LAN.
On machines using the default `physical` namespace,
WireGuard keeps its UDP socket there and its interface in the workload.
For changing uplinks, set `idr.network.wireguardMTU.enable = true` on
both machines to [adjust the MTU per peer](../network/README.md#adapt-wireguard-to-the-path-mtu).
This also lets the workload firewall accept tagged probe requests on
WireGuard after the workload's own input rules.

`portRange` defaults to `30000`-`32767`. The first port is reserved for UDP health
checks; WireGuard instances use the remaining ports. When the range changes,
each running workload moves to a port in the new one and keeps its
connections. A new first port also restarts the agent, and with it the
workload of an active singleton.

Give each cluster its own `ipv6Prefix`: `fd` and ten random hexadecimal digits, as
three groups. Use the same prefix on all machines in the cluster.

Set `idr.mesh.id` on a modular service to give it a mesh workload. Each
role declares the IDs of its services in its
[metadata](../../docs/mk-role.md#role-metadata), where their peers read
them. The machine's mesh module provides these options to nested services too.
Set `idr.mesh.enable = false` on a service to keep its ID configured
while running it outside the mesh.
Mesh workloads enable the [service preset](../systemd/README.md#modular-service-preset)
by default. Set `idr.preset.enable = false` on the service to opt out.

```nix
# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "222222222222";

# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "333333333333";
```

```nix
# nix/role/shop/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."shop-${meta.id}" = {
  idr.mesh.id = meta.shopId;
  idr.mesh.peers.${top.self.idr.meta.roles.orders.ordersId}.psk = {
    sopsFile = ./mesh-psk.enc.json;
    key = "psk";
    generate.wireguard.psk = true;
  };
};
```

The [generator](../secrets/README.md#generate-a-sops-value) creates one
PSK for the pair of services. To share it, import the module that the shop
provides for orders. The PSK must have a [secret source](../secrets/README.md#secrets-in-module-options)
that both machines can read.

```nix
# nix/role/orders/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."orders-${meta.id}" = let
  shop = config.system.services."shop-${top.self.idr.meta.roles.shop.id}";
in {
  imports = [shop.idr.mesh.peers.${meta.ordersId}.module];
};
```

The module sets `idr.mesh.id` to the ID of orders by default. This enables
the mesh workload. Use the same ID in all peer declarations for this
service and in any explicit `idr.mesh.id` setting.

For a service on another machine, take the module from that machine's
configuration. The PSK's SOPS file needs the machines of other projects that
read it in its `recipientMachines`.

Replicas share the service ID and peer declarations. To declare peering
between replicas, add the service's own ID to `peers`.

Use `<id>.mesh`, with the peer's ID, to connect to the [ports the peer opens](#firewall)
to this service. Mesh DNS records have a 5-second TTL. A workload uses at most
4096 instances of each peer service; set `idr.mesh.peers.<id>.maxInstances` to
change that.

### Signed access

An enrolled machine can add or retire workloads and change their peers
without a deployment of the RBAC controller. A trusted operator signs the
machine's complete list of service IDs. The controller grants read and
write access to hosted services and read access to their peers. Disabled
services keep their permissions until removed from the configuration.

Use a separate signing key for each mesh. Declare it in the project that
evaluates its machines. Here the controller is on `alpha`. Keep the
[recipients](../../docs/mk-role.md#optional-secrets) of its dedicated SOPS
file limited to the authorized operators and the controller machine.

```nix
# nix/machine/alpha/flake-module.nix
top: {...}: {
  idr.secrets.main-signing = {
    sopsFile = ./config/mesh-signing.enc.json;
    key = "signer";
    generate.ssh.type = "ed25519";
  };
}
```

Add the authority to each machine's existing cluster settings. The
identity defaults to `idr.preset.base.id`. On a machine without it, set
`authorization.machine` to a unique stable ID of twelve lowercase hex digits.

```nix
# nix/machine/beta/config/mesh.nix
top: {...}: {
  idr.mesh.etcd.main.authorization.authority =
    top.idr-lib.meshAuthority top.config.idr.secrets.main-signing;
}
```

Configure the trusted authority independently on the controller. Retain
the cluster's existing endpoint and password settings.

```nix
# nix/machine/alpha/config/etcd.nix
top: {lib, ...}: {
  idr.etcd.clusters.main.rbac = lib.mkMerge [
    {
      # ... the cluster's root password
      mesh.authority = top.idr-lib.meshAuthority top.config.idr.secrets.main-signing;
    }
    (top.idr-lib.meshRbac "main" top.inputs.self.nixosConfigurations)
  ];
}
```

Enter the development shell with signing access after changing the
configuration. IDR writes the signatures to `signer_access_unencrypted`
alongside the encrypted key. Commit the file with the configuration.
CI can build a signed configuration without the signing key.

Deploy the machines and controller in either order. An agent that
switches first retries publication. A controller that switches first
preserves the existing service grants until the first valid declaration.
A new workload cannot register until both have upgraded. When startup
depends on that registration, enroll with the existing workload set first.
Once enrolled, deploy only the machines whose workloads or peers changed,
in any order. Adding or removing a machine or changing its etcd login
still requires a controller deployment.

[Rotate the key](../../docs/key-rotation.md#generated-secrets) after
deploying the prepared verification key on the controller. The new key
signs all declarations. Deploy the controller and all enrolled machines
within 24 hours of promotion, in any order. The previous key can verify
requests for 48 hours. `--force` discards both former keys and can
interrupt service until the new declarations and trust are deployed.
See [checking access and limiting rollback](../../docs/mesh-operations.md#signed-access).

### Network placement for modular services

Each mesh workload owns a [network namespace](../network/README.md) named
after its full systemd unit without `.service`. Join it to share its mesh
identity, DNS and network access. Give the joining service its own credentials.

```nix
# nix/role/orders/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."worker-${meta.id}".idr.network.join = "orders-${meta.id}";
```

Without a program, `orders` provides the network for other services.
Joining changes the OTLP and Pyroscope addresses. Use each service's
[generated endpoints](../telemetry/README.md#what-the-collector-reaches).

Stopping the main unit keeps the namespace, registration and mesh address.
Peers can still use the address. Service DNS omits the stopped instance,
and it releases its application leases. Joined services run independently.
Disable or remove the workload to retire it. For
[singletons](#a-single-active-instance), use the candidate maintenance procedure.

### Attach an existing namespace

A runtime that manages its own network namespaces can connect each of them to
the mesh as an instance of a service. Declare the service and its peers once
on the machine.

```nix
# nix/role/shop/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
idr.secrets."web-orders-${meta.id}" = {sopsFile = ./web-orders-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
idr.mesh.templates."web-${meta.id}" = {
  id = meta.shopId;
  peers.${top.self.idr.meta.roles.orders.ordersId} = {
    psk = config.idr.secrets."web-orders-${meta.id}";
    inbound.http = {proto = "tcp"; port = 8080;};
    names = ["orders.example.com"];
  };
};
```

Orders declares the shop's ID as its peer. Ordinary replicas can share
the service ID. If an instance name is in use, the new instance waits for its
release.

Run these commands as root. The key is 64 lowercase hexadecimal digits. Use a
new one for each instance that the runtime starts, such as a SHA-256 digest of
its unique ID, and keep it until `detach` succeeds. The instance name, here
`shop`, is optional.

```console
idr-mesh ctl attach web-<role-id> "$key" /run/netns/shop-<role-id> shop
idr-mesh ctl readiness "$key" ready
idr-mesh ctl readiness "$key" draining
idr-mesh ctl detach "$key"
```

`attach` sets up the WireGuard interface and its firewall. Registration and
peer discovery continue afterwards. An attached instance uses
[machine connectivity](../connectivity/README.md) like the machine's own
workloads. With
[per-peer MTU adjustment](../network/README.md#adapt-wireguard-to-the-path-mtu),
peers adapt what they send to the instance, while its own interface keeps an
MTU of 1420 bytes. The `state` in
`/run/idr-mesh-attachments/views/<key>.json` holds the instance's `address`,
null until it is assigned, the peers' names in `aliases` and the installed
`peers`. Send new work only to peers with a non-null `weight`. The runtime
provides DNS in the namespace and keeps its other interfaces. Do not let the
application administer the namespace.

Report `ready` when the application can serve, `unready` after a failed check
and `unknown` while its health is uncertain. Reports do not expire. When the
runtime restarts, check each application again and update its report.
Report `draining` before stopping the application and detach afterwards,
which also works without etcd. Repeat an interrupted command with the same
key. Removing a template detaches its instances during the switch.

#### Trust a peer's certificates

If the application has to trust a [peer's authority](#trusted-certificates),
for example behind an egress that inspects HTTPS, grant it in the template.

```nix
# In idr.mesh.templates."web-${meta.id}", in its peer for orders
trust = ["ca"];
```

The `state` in `/run/idr-mesh-attachments/trust/<key>.json` then names a
`directory`. Copy its files for the application once `missing` is empty, before
the start, and again whenever `directory` changes. `certs/ca-certificates.crt`
is the whole bundle and `trust/<id>/ca.pem` one peer's authority.

While `adopted` is false, have all processes that use the files read the new
copy. Replace them, or reload them and verify the result. Then confirm the
`generation` that you copied.

```console
idr-mesh ctl adopt "$key" "$generation"
```

The peer keeps its previous authority until every instance has confirmed
the new one. If the generation has changed again, the command fails. Copy
the current files and start over. When you withdraw the grant, the switch
removes the file. Delete the copies then.

### Names

Resolve domain names to a peer's instances in this workload:

```nix
# In the shop's service, in its peer for orders
names = ["vault.example.com" "*.example.com"];
```

A leading `*.` covers the names below a domain that no other name matches. A
name can belong to only one peer. Exact names return IPv6 addresses directly.
For a wildcard, an AAAA answer includes a CNAME to the peer's mesh name and
its IPv6 addresses. Changing the names does not restart the workload.
While no instance can serve a declared name, the resolver returns `SERVFAIL`,
also for a name inside a forwarded DNS zone.

To discover the ready named instances and their ports, declare SRV records
in the workload that looks them up. This works for routed peers too.

```nix
# In the shop's service
idr.mesh.srv.${top.self.idr.meta.roles.orders.ordersId}."_orders._tcp.seed" = 8080;
```

A lookup of `_orders._tcp.seed.<id>.mesh`, with the ID of orders, returns one
target such as `orders-1.<id>.mesh` per ready named instance, each at port 8080.
The peer still declares inbound access separately.

Configure [other DNS names and upstream resolvers](../network/README.md#resolve-names)
in `idr.network.dns`.

### Shared values

A service can keep JSON values in etcd for its instances, and for the peers that
read them. Declare the names in the service that shares them:

```nix
# In the orders service
idr.mesh.shared = ["greeting"];
```

To set `greeting`, write the proposal as root in `/var/lib/idr-mesh/drafts` on
any machine that runs orders. Set its group to `idr-mesh` and its mode to
`0640`. Use `mv -T` to move the file into
`/var/lib/idr-mesh/shared/<unit>/<prefix>-<id>/proposals/`. This directory
exists after the workload's first start. Use the workload's unit name, the
mesh's `ipv6Prefix` with dashes in place of colons, and the service ID.

```console
# echo '{"replaces": null, "value": "hello"}' | install -m 0640 -g idr-mesh /dev/stdin /var/lib/idr-mesh/drafts/greeting.json
# mv -T /var/lib/idr-mesh/drafts/greeting.json /var/lib/idr-mesh/shared/orders-<role-id>/fd5a-1c3e-9b27-333333333333/proposals/greeting.json
```

The agent stores the value and removes the proposal. On every machine that runs
orders, the workload then reads `/run/idr-mesh/shared/<id>/greeting.json`, with
its own ID:

```json
{"version": 1, "revision": 1234, "value": "hello"}
```

Every file that the mesh writes for a workload names the `version` of its
format, 1 now. Take a file of another version as if it were not there.

To change the value, propose again with `"replaces": 1234`, the `revision` of the
stored value. `null` only sets a value that does not exist yet. A proposal whose
`replaces` no longer matches is dropped: when two machines propose at once, one
value is stored, and both read it. A value in etcd that is not JSON reads as a
string, its bytes decoded as UTF-8, so that a proposal can replace it.

A peer in the same cluster reads the value as the same file once it declares:

```nix
# In the shop's service, in its peer for orders
shared = ["greeting"];
```

The value stays until it is replaced, also while no instance runs. A change
replaces the files without restarting the workloads.

### Acknowledging a shared value

A worker can signal that it finished the work described by a shared JSON
object. Declare the field to clear and the [lease](#workload-details) the
instance must hold.

```nix
# In the orders service
idr.mesh = {
  shared = ["tasks"];
  leases = ["apply"];
  units = ["worker"];
  acknowledgements.tasks = {
    unit = "worker";
    lease = "apply";
    removeField = "pending";
  };
};
systemd.services.worker.serviceConfig = {
  RuntimeDirectory = "orders-${meta.id}-worker";
  ExecStart = "/path/to/worker";
};
```

After processing revision `1234`, the worker creates the empty file
`$RUNTIME_DIRECTORY/acknowledged/tasks/1234`, creating the directories as
needed. If the worker has several runtime directories, use any one of them.
Omit `unit` to acknowledge from the main service.

Mesh checks the lease and proposes removing only `pending` from the stored
object. A newer revision makes the acknowledgement stale. The worker can
repeat the signal while the field is still present by recreating the file.

### Declarations

Instances can apply one declaration to a state that they share, such as the
users of a cluster. They then follow the declaration that an instance
received last. While a deployment reached only some machines, or after a
machine missed it, the other instances apply nothing. So a machine with an
older declaration never undoes a newer one.

Declare the file whose content is the declaration, without secrets, and the
secrets that the unit applies with it. Run its `check` in the unit that
applies it:

```nix
# In the orders service, written as {config, ...}: { ... }.
# The role module takes pkgs as an argument.
idr.mesh.declarations.users = {
  file = pkgs.writeText "users.json" (builtins.toJSON {alice.roles = ["admin"];});
  share = true;
  secrets = [config.idr.secrets.alice-password];
};
idr.mesh.units = ["apply"];
systemd.services.apply.serviceConfig = {
  Type = "oneshot";
  ExecCondition = lib.escapeShellArgs config.idr.mesh.declarations.users.check;
  ExecStart = "...";
};
```

A changed secret also makes a newer declaration. `check` itself does not read
the secrets. With `share = true`, the file must be public JSON. Its content
travels with the declaration as `value.content` in the shared file. Other
instances and peers that subscribe to `users` can read it.

`check` prints its answer and exits with:

- 0 when the service follows this instance's declaration. Apply it.
- 1 when the service follows another declaration, or none yet. Apply
  nothing.
- 2 when it cannot tell. Apply nothing and ask again later.

`check` also answers 2 until the mesh has read the stored value from etcd
since the workload's namespace came up or its watch failed. A workload that
starts again waits for a fresh read before applying its declaration.

- `check` runs in any unit of the workload.
- With `ExecCondition`, a start that comes too early skips the unit. Start it
  again later, for example from a timer.
- A program that applies in passes runs `check` before each pass, and before
  each step that removes something.
- For a single writer, set `idr.mesh.declarations.users.lease = "apply";`
  alongside `file` and `secrets`. Only a ready instance with the current
  declaration can hold this [lease](#workload-details). Check both the
  lease and the declaration before each write.

With `--json` after `check`, as
`config.idr.mesh.declarations.users.check ++ ["--json"]`, it exits the same
way and prints one object in place of the line:

```json
{"version": 1, "answer": "current", "own": true, "generation": 1796000000, "message": "current: ..."}
```

- `answer` is `current`, `another` or `unknown`, as the exit codes 0, 1 and 2.
- `own` tells whether the stored declaration is this instance's. It is null
  with `unknown`.
- `generation` is when an instance first saw the stored declaration, in
  seconds since 1970. A larger value is newer, and it lies ahead of the real
  time if that instance's clock did. It is null with `unknown`, and while no
  declaration is stored.

Each machine records when its instance first saw the declaration, and keeps
the record across reboots. An instance proposes its declaration while its
workload runs. The service keeps the newest declaration as the shared value of
the declaration's name. A rollback is a newer deployment of an older
declaration, so it takes effect.

### Trusted certificates

A shared value can carry certificates for peers to trust, such as a CA. Put them
in the value's `certificates` list, each as one PEM certificate:

```json
{"certificates": ["-----BEGIN CERTIFICATE-----\n...\n-----END CERTIFICATE-----"]}
```

If orders shares such a value as `ca`, the shop trusts its certificates with:

```nix
# In the shop's service, in its peer for orders
trust = ["ca"];
```

The shop's workload then accepts TLS servers whose certificates `ca` signed, in
addition to those the system trusts.

Every mesh workload has a bundle of its own at
`/etc/ssl/certs/ca-certificates.crt`, with the system's certificates and those
it trusts. `SSL_CERT_FILE`, `NIX_SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE` and
`NODE_EXTRA_CA_CERTS` point to it. Its start waits up to two minutes for
certificates that it trusts but has not received yet. A change replaces the
bundle without restarting the workload. Programs that read it only at start see
the change after a restart.

### Certificates

Set `idr.mesh.tls.caSecret` to a secret reference for the same passphrase on
every instance. The instances share a certificate authority as the value `ca`.
For each certificate, set `certificates.<name>.names` to the names or IP
addresses peers use to reach the service.

```nix
# In the orders service
idr.mesh.tls = {
  caSecret = {
    sopsFile = ./orders-ca.enc.json;
    key = "passphrase";
    generate.password = {};
  };
  certificates.server.names = ["orders.internal"];
};
```

`generate.password` creates the passphrase that protects the shared
signing key. The mesh issues and renews each instance's certificates
daily. For a stable identity issued before deployment, see
[private authorities](../idr/certs/README.md#certificate-authorities). Set `certificates.<name>.days` to
the number of days the certificate is valid (default 7, minimum 3). The
workload reads the certificate and chain from `/run/idr-mesh/tls/<name>.pem`
and the private key from `/run/idr-mesh/tls/<name>.key`. In the workload
configuration, `config.idr.mesh.tls.certificates.<name>.cert` and `.key` give
these paths.

A certificate with `certificates.<name>.spiffe = "<path>"` also carries the
SPIFFE ID `spiffe://<service id>.mesh/<path>`, which identifies its holder.
A peer that trusts the authority verifies such IDs with
`/run/idr-mesh/trust/spiffe.json`. The bundle maps each service's trusted
`ca` value to its trust domain, `<service id>.mesh`, and leaves out other
trusted values. A verifier that
admits several services, such as an Envoy listener, distinguishes them by
their source too, as Envoy's
[mesh certificates](../envoy/README.md#mesh-certificates) describe.

When a certificate changes, `onRenew` applies to every unit of the running
workload. Set it to `reload` (the default), `restart`, or `none`.

A peer that imports the service's `peers.<id>.module` trusts the authority
automatically. On another peer, set `names` and `trust = ["ca"]` for the
service.

```nix
# In the shop's service, in its peer for orders
names = ["orders.internal"];
trust = ["ca"];
```

The peer's trust bundle at `/etc/ssl/certs/ca-certificates.crt` includes the
authority's certificate. The peer can read that certificate alone at
`/run/idr-mesh/trust/<peer id>/ca.pem`.

With `limitNames = true` (the default), the authority may sign only for the
names that the service's `certificates.<name>.names` list or have listed, and
for the names below them. Adding a name outside that limit replaces the
authority. The new name appears on the certificate once every peer relies
on the new authority. Run `idr-mesh status` as root. It lists instances that
still rely on the old authority under `holdouts`. Restart peers that read their
trust only at startup. The list includes an
[attached instance](#trust-a-peers-certificates) until its runtime confirms the
new authority. Existing names keep working throughout.

Changing the passphrase also replaces the authority. Peers keep accepting the
service during the change. An authority made with `limitNames = false` keeps
no limit until then.

### Several clusters

Each cluster in `idr.mesh.etcd` holds a mesh of its own. Give each a different
`ipv6Prefix`. Two of them can use the same etcd if each has its own user. With
more than one cluster, choose the default:

```nix
idr.mesh = {
  defaultEtcd = "main";
  etcd.other = {
    ipv6Prefix = "fd7a:3e19:c204";
    endpoint = "http://other.etcd.internal:1023";
    username = "mesh-${config.networking.hostName}";
    password = {
      sopsFile = ./mesh-etcd-other.enc.json;
      key = "password";
      generate.password = {};
      rotate = null;
    };
  };
};
```

Register a service in another cluster with `idr.mesh.etcd = "other";`. Moving a
service to another cluster restarts its workload.

Derive each cluster's users on its RBAC machines with `meshRbac "<cluster>"`.

### Links

A service can link directly to a peer in another cluster on the same machine.
Declare the peer on both services, with the other's cluster and without a
PSK. To also route connections to the peer's own peers, list them in `routes` on
both services. To link a peer in the service's own cluster, set `link = true`
on both services. Each then reaches only the other's instance on this machine,
as a gateway does in front of its backend.

```nix
# Here roles is top.self.idr.meta.roles.
# In the shop's service, in main, in place of its peer for orders above
idr.mesh.peers.${roles.orders.ordersId} = {
  etcd = "other";
  routes = [roles.billing.billingId];
};
# The cache, in main, declares the shop with link = true as well
idr.mesh.peers.${roles.cache.cacheId}.link = true;

# In the orders service, in other, with billing as a peer and with
# idr.mesh.id = roles.orders.ordersId in place of the shop's module
idr.mesh.peers.${roles.shop.shopId} = {
  etcd = "main";
  routes = [roles.billing.billingId];
};
```

The mesh name of orders and the peer's `names` resolve to the peer's address
on the link. Connections to billing's mesh name go through the linked peer.
Billing sees them as coming from orders and opens ports to that peer to
accept them. Adding or removing a link does not
restart the workloads.

For a local connection independent of mesh identity and peer permissions,
[connect the namespaces](../network/README.md#connect-two-namespaces)
by name. Local placement alone does not change how a mesh peer connects.

### Gateway traffic

Use the gateway's `idr.network.links.physical` to
[publish ports](../network/README.md#publish-ports) or
[route traffic](../network/README.md#route-traffic) through the uplink.

The workload reads the host's public addresses, configured or discovered, as
`/run/idr-mesh/host/addresses.json`:

```json
{"version": 1, "publicAddresses": ["2001:db8::10", "203.0.113.10"]}
```

### Firewall

On the receiving workload, list the TCP or UDP destination ports the peer's
instances may address, individually or as ranges.

```nix
# In the orders service
idr.mesh.peers.${top.self.idr.meta.roles.shop.shopId}.inbound = {
  postgresql = {proto = "tcp"; port = 5432;};
  media = {proto = "udp"; port = {from = 50000; to = 60000;};};
};
```

By default the workload refuses connections to unlisted ports at once, so
omitting `inbound` opens no ports to that peer. The workload may connect to
any port its peer accepts. To withdraw only the media ports from an
imported module, set the peer's `inbound.media.enable = false;`.

Use the service's own ID for connections between replicas. The same setting
applies to [linked peers](#links) in another cluster.

To accept or refuse traffic from any peer before checking that peer's
ports, add nftables rules to `idr.mesh.firewall.input`. Both the rules and
the port grants apply to new TCP connections and to every datagram in a
UDP flow the peer started. Withdrawing a grant leaves established TCP
connections and replies to the workload's own requests alone.

```nix
idr.mesh.firewall.input = ''
  tcp dport 9100 accept
'';
```

Use `idr.mesh.firewall.output` to restrict what the workload sends over the
mesh. Outgoing traffic is allowed by default.

For rules that cover every interface, use a
[namespace table](../network/README.md#filter-traffic-and-confine-services).

### Health checks and rolling restarts

Every instance reports readiness. With no health checks, a running unit
is ready. A workload that only supplies a network is ready when its setup
completes. To test the application itself, add health checks in the role.

```nix
# nix/role/shop/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.shop;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."shop-${meta.id}" = {
      # ... process and mesh ID
      idr.mesh.peers.${top.self.idr.meta.roles.orders.ordersId} = {
        # ... preshared key
        dependency = "any";
      };
      idr.mesh.startupCheck = [
        (lib.getExe pkgs.curl)
        "--silent" "--fail" "--globoff" "--noproxy" "*" "http://[::1]:8080/started"
      ];
      idr.mesh.healthChecks.ready.http = {
        port = 8080;
        path = "/ready";
      };
      idr.mesh.rolling = {
        enable = true;
        maxUnavailable = 2;
        maxConcurrency = 1;
        wait = 10;
      };
    };
  };
}
```

A check is one of `http`, `tcp`, `grpc`, `dns` or `exec`, a command that
exits zero when the instance can take work. Checks run in the workload, the
network ones against `::1` unless `host` names another address. Peers resolve
the service's names to, and read under [`instances`](#workload-details), only
the instances whose checks pass.

Systemd waits for local startup. A cluster member can be `active` while
it waits for peers, and stay `unready` in `idr-mesh status` until it can
serve. Give such a member a health check. Use its native systemd notification
for startup when available. Otherwise, `startupCheck` can run a local
command until it first succeeds. Here `/started` confirms that the
member has loaded its data and joined the election. The mesh continues
checking `/ready` throughout the life of the process.

Before switching, IDR checks the local instance and the other replicas
it sees under the service's own mesh ID. When a deployment waits for a
replacement in a healthy cluster, it requires both local startup and
passing health checks. Losing a peer during the switch does not relax
that requirement.
Set `idr.mesh.verificationTimeoutSeconds` on the machine to change the
two-minute limit.

During bootstrap or recovery of a degraded cluster, local startup is
enough. This includes a first deployment with no local view of the
cluster. A replica whose registration expired counts as absent until it
returns or is retired. Without peering between replicas, only local
readiness is visible. Reloads and unchanged services keep their invocation
and skip verification.

Mark a peer as a `dependency` on the client that needs it. With `"any"`,
one registered, ready member is enough. With `true`, every visible member
must be registered and ready. If the requirement is unmet before the switch
or no member is visible, the switch queues the client's start or restart
without waiting for it. While the client is stopped, the mesh uses the view
of a running workload on the same machine that sees the peer. Without one
it waits only if the client saw the peer before. The client
must handle the outage, for example by retrying connections or letting
systemd restart it. Keep a health check that fails until it can serve.
This works with or without rolling restarts. The switch can succeed while
the client is still failing to start.

A module can list peer IDs in `idr.mesh.dependencies` to default their
`dependency` to `"any"` where the role declares them. List other units
that need the same peers in `idr.mesh.dependents`, for example `["apply"]`
for `shop-<role-id>-apply.service`. Units of the service ordered after these or
after its main unit follow automatically.

With `idr.mesh.rolling.enable`, deployments and `systemctl restart` share
a limit across the replicas of a service. The default `maxUnavailable = 1`
allows one restart at a time. A replica counts as unavailable as soon as
it reserves a restart, even while its checks still pass. A registered
replica that is unready or stopped also counts, and each replica counts
only once. Alternatively, set `minReady` to the number of other replicas
that must stay ready. Use the same policy on all replicas.

With three healthy replicas, `maxUnavailable = 2` alone lets two restart
together. If one is already down, only one more can restart. The example
adds `maxConcurrency = 1` to restart one at a time in either case. This
matters when concurrent application checks could both pass before either
process stops. Choose a limit that preserves quorum. Maintenance operations
that take a service-wide turn still run exclusively.

During an upgrade, IDR admits one restart at a time until all registered
replicas support concurrent reservations. Before downgrading an agent
to a version without this support, let concurrent restarts finish.

Both limits accept a count or a percentage of registrations. For three
replicas, `minReady = "50%"` requires two ready replicas and
`maxUnavailable = "50%"` allows one unavailable replica. A limit can
prevent any restart. An instance already reporting `unready` can restart
to recover. With the default limit, a sole replica must remain alone for
one mesh lease interval before it can restart.

[Attached instances](#attach-an-existing-namespace) count as replicas too.
A policy can require up to 4998 other ready replicas. If the mesh uses an etcd
that IDR does not run, or for more replicas, set `max-txn-ops` on each
[etcd server](../etcd/README.md#cluster-members) to at least `2 * N + 4` for
`N` required ready replicas.

Once admitted, the instance stops taking new work and allows
`drainSeconds` (10 by default) for cached routes to expire. A sole replica
skips this delay. Each replacement frees its reservation when it becomes
ready. The first deployment that enables rolling restarts cannot
coordinate an existing instance's restart.
If that deployment only reloads it, restart it once. Register secret changes
with [`idr.secrets-restarts`](../secrets/README.md#connect-a-service).

For an application that must agree to a restart, set
`idr.mesh.rolling.restartCheck = ["/path/to/check" "argument"];`. The host
runs it as root after routing grace, within the remaining admission timeout.
A failure cancels the restart and fails a deployment waiting for it.
An explicit stop skips the check.

On `SIGTERM` the program must finish the work it accepted and exit within
its unit's `TimeoutStopSec`. Set `idr.mesh.rolling.wait` to choose how long
a deployment waits for a running instance to restart.

| `wait` | What the deployment waits for |
|---|---|
| `null` (default) | Admission, shutdown, local startup and any required health checks. |
| `0` | Staging the change. The restart runs in the background. |
| A positive integer | Up to that many seconds for the old process to exit after systemd begins shutdown. If it exits in time, the switch waits for startup and health as for `null`. Otherwise the restart continues in the background. |

In the example, the ten seconds start after admission and routing grace.
If the old process exits after one second and the replacement takes a
minute to start, the switch waits for that minute. If a call lasts an
hour, systemd continues the same restart after the switch finishes.
If another deployment arrives during shutdown, the replacement starts
with the latest definition. One that arrives while the replacement is still
starting replaces it.

If there is no room to restart, `null` waits for admission and fails after
`admissionTimeoutSeconds` (480 by default). A numeric `wait` leaves the
restart pending in the background. Allow for the waits in the machine's
[`activationTimeout`](../../docs/deployment.md#connection-settings-and-timeouts).

A directly published port still requires traffic readiness for handoff.
Other units ordered after this service can also keep a switch waiting.
`wait` only affects deployments. A manual `systemctl restart` still waits
for systemd to finish the restart.

For a background restart, check `rollout.current` in `idr-mesh status`.
It becomes true when the deployed definition is running and serving.
To wait for a specific deployment in a pipeline, also match `desired`
against the digest from that deployment's system profile.

```sh
# $system is the store path of the deployed system.
digest=$(jq -r .generation "$system/etc/idr-mesh/rolling/shop-<role-id>.json")
idr-mesh status | jq -e --arg digest "$digest" '.workloads["shop-<role-id>"].rollout | .desired == $digest and .current'
```

The metrics `idr_mesh_rollout_current` and `idr_mesh_rollout_info`, with both
definitions' digests as labels `desired` and `running`, tell the same.

### Several instances on one machine

Declare the service under several names, as for a program that uses one CPU
core:

```nix
# nix/role/orders/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.orders;
  cfg = config.idr.roles.${meta.name};
  orders = {
    # ... process, mesh ID, peers and health checks
    idr.mesh.rolling.enable = true;
  };
in {
  key = toString ./nixos-module.nix;
  # The generated enable option, with the number of instances beside it.
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the orders role";
    instances = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Instances of orders on this machine.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.services = lib.genAttrs (map (i: "orders-${toString i}-${meta.id}") (lib.range 1 cfg.instances)) (_: orders);
  };
}
```

Each name runs an instance of the same service, with a mesh address and a
network namespace of its own, so all listen on the same port. Peers balance
their work over them as over replicas on other machines. The same restart
limit applies across machines. Allow for earlier restarts in
`admissionTimeoutSeconds`. A published port belongs to
one instance only. A service with a peer in another cluster runs a single
instance on the machine. Give each instance its own state and runtime
directories, by its unit name. Each instance is a
[telemetry source](../telemetry/README.md) of its own, named after its unit.

### Workload details

A workload reads each declared peer's instances, with their mesh addresses and
weights, as `/run/idr-mesh/peers/<peer id>.json`: under `instances` those that
take new work, and under `members` all of them, with their state and
[health checks](#health-checks-and-rolling-restarts):

```json
{
  "version": 1,
  "instances": [{"address": "fd5a:1c3e:9b27:3333:3333:3333:0000:0001", "weight": 4}],
  "members": [
    {"address": "fd5a:1c3e:9b27:3333:3333:3333:0000:0001", "weight": 4, "state": "ready", "checks": {"ready": "pass"}},
    {"address": "fd5a:1c3e:9b27:3333:3333:3333:0000:0002", "weight": 4, "state": "draining", "checks": {"ready": "pass"}}
  ]
}
```

Send new work to `instances`. Work that an instance has accepted stays with
it while its state is `draining`. The other states are `ready`, `unready`
and `unknown`. An instance whose registration expired, as on a machine that
is cut off from etcd or gone, stays with its last state and
`"registered": false`. So does every instance while the workload's own
registration is not in etcd. Like mesh DNS, `instances` prefers ready peers
with a current registration. If none is registered and ready, it includes
the peers last known to be ready.

Set `idr.mesh.weight` per machine to publish its capacity relative to the
service's other instances (default 1). Mesh DNS returns the eligible addresses and
chooses the first AAAA record by weight. With weights 3 and 1, the heavier
replica comes first in about three quarters of fresh answers. This applies to
service IDs, declared DNS names and services reached through a linked peer.
DNS preserves the integer ratio when its reduced weights fit in 1–255 and
approximates it otherwise.
While another instance is registered, it leaves out an instance whose
registration expired, as on a machine that is cut off from etcd.
Clients that cache answers or reuse connections can see a different traffic split.

List additional units that run with the main unit in `idr.mesh.units`.
Give a unit that runs once `Type = "oneshot"`: the others start again
whenever they exit. For a helper that needs only the workload's network and DNS, use
`idr.network.units`. This keeps the workload's shared files private.
Set their [network capabilities](../network/README.md#filter-traffic-and-confine-services)
in the same service.

```nix
# nix/role/orders/nixos-module.nix, in the orders service
idr.mesh.units = ["worker"];
systemd.services.worker.serviceConfig.ExecStart = "/path/to/worker";
idr.network.keepCapabilities.services.worker = ["CAP_NET_RAW"];
```

A lease is held by one instance of a service at a time:

```nix
idr.mesh.leases = ["registration"];
```

Each instance reads `/run/idr-mesh/leases/registration.json`, as
`{"version": 1, "held": true, "until": 1795684000}`, and holds the lease while `held` is true
and the time, in seconds since the epoch, is before `until`. When the holder
stops, another instance takes the lease at once; when it loses etcd, only
after that time.

Programs that do not start without an IPv4 interface run with
`idr.mesh.ipv4Placeholder = true`, which gives the workload the address
`192.0.0.8` on an interface of its own. Nothing is reachable through it.

### Named instances

A role can run on any number of VMs with the same configuration.
Generate a name on each VM when the instances must find one another
individually, as in [RabbitMQ](../rabbitmq/README.md#a-cluster).

```nix
# In the orders service
idr.mesh = {
  id = meta.ordersId;
  instanceName.generate = true;
  peers.${meta.ordersId} = {
    psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
    # ... inbound ports for the other instances
  };
};
```

The VM keeps its name in `instance-name.json` in `idr.dataDirs.default.path`, or under
`/var/lib/idr-mesh-names` otherwise. To choose a different location, set
`instanceName.path` to a file in a private directory owned by root.
For generated names, reading `idr.mesh.instanceName.path` returns the
effective path even when you leave it unset.
Move the file with the instance's data. Each new VM needs its own empty
storage. For an explicit name, set `instanceName = "orders-1";` instead.
Names are unique within a service. A new instance waits for a name in use.

The workload reads its own name in `/run/idr-mesh/host/instance.json`
as `{"version":1,"state":"orders-1"}`. Peers in the same mesh see
`name` in the [instances file](#workload-details). They also get a hosts
file at `/run/idr-mesh/peers/<id>.hosts` with the named members'
current IPv6 addresses, including members still starting or draining.
The local hosts file lists this instance at `::1`. In mesh DNS,
`orders-1.<id>.mesh` follows its current mesh IPv6 address,
even during startup and draining. The service name `<id>.mesh`
still selects ready instances.

A program that takes its peers as a numbered range needs labels of its
own choice. Name a [shared value](#shared-values) that maps each label to
an instance name:

```nix
idr.mesh.aliases = "places";
```

```json
{"aliases": {"node-1": "i-3f0c6a1e-5b7d-4c1e-9a52-0d6f8e2b7c41", "node-2": "orders-1"}}
```

The service's instances then resolve `node-1.<id>.mesh` and read
`node-1` in the hosts file, as they do the member's name. A changed value
restarts nothing. Other services see the names only.

Some TCP clients resolve every member before starting. If the shared value
`members` holds `{"voters": ["orders-1", "orders-2", "orders-3"]}`, keep
those names resolvable in this workload while their owners are away.

```nix
# In the orders service
idr.mesh.dnsFallback = {value = "members"; field = "voters";};
```

TCP connections to a missing member fail immediately. Use this only
when the client looks up the name again on retries, so it picks up the
member's mesh address on its return.

The address can change in a running namespace. Store names for peer
identities. If the program binds or advertises its own address at startup,
set `idr.network.restartOnAddressChange = true` on that service.
The mesh asks systemd to restart the running service on reassignment. List
any additional units that also read the address at startup in
`idr.network.restartUnitsOnAddressChange`. The first assignment and a renewal of the same
address leave them running.

For a cluster that needs one member to start first, set
`idr.mesh.initialInstance = "founder";` in the same service. The mesh
records the winning instance's name in the [shared value](#shared-values)
`founder`. It stays there even when every instance stops.

### A single active instance

Set `idr.mesh.singleton.enable = true` on each candidate. Use the same
cluster, service ID and peers on every machine. The elected machine holds
an etcd lease and starts the main service, its `idr.mesh.units` and
`idr.network.units`, and any services that
[join its namespace](#network-placement-for-modular-services). Instances of
templates such as `job@` in `idr.network.units` start on demand and stop
with the owner. Peers use one IPv6 address ending in `ffff:ffff`. On
takeover they learn the new owner's endpoint and WireGuard key. Nix modules
can read the address from `idr.mesh.singleton.address`.

Set `idr.mesh.etcd.<cluster>.leaseTTLSeconds` to at least 10. The owner
requests the smaller of that value and 15 seconds. A standby needs an
etcd quorum and can take over once the granted lease expires or the owner
releases it. Each lease confirmation permits traffic for up to six seconds,
bounded by the lease deadline. If the agent stalls, the kernel blocks traffic
crossing the workload's network namespace and the gateway's declared IKE/ESP flows.
A clean handover closes these paths and waits briefly for the member units
to stop. If a stop fails or takes longer, the old lease expires.

A deployment that restarts the mesh agent can also stop the active singleton,
even when the activation plan lists no change to the application. Allow for
the application's full startup time after the next election.

To start and stop additional host services with the owner, list their names
without `.service` in `idr.mesh.singleton.units`. Host resources outside
the fenced packet paths need their own mechanism for enforcing ownership
when a machine or stop hook stalls. For a health check, declare
[`idr.mesh.healthChecks`](#health-checks-and-rolling-restarts), or point
`idr.mesh.singleton.readyFile` at a file the workload maintains under
`/run`. Set `readyMaxAgeSeconds` for a file the workload refreshes. If the
checks do not pass, or the file stays missing or stale, for
`healthTimeoutSeconds` (45 by default), the owner yields. IPsec gateways
also block IKE and ESP on their inactive public endpoints.
[IPsec gateways](../ipsec/README.md)

Check ownership with `systemctl is-active idr-mesh-active@<service>.target`.
A standby keeps its namespace ready. To take a candidate out of rotation
for maintenance, stop `idr-mesh-netns@<service>.service`. Start it again
when the machine can serve.

### Monitoring

Run `idr-mesh status` as root to print the mesh state of each workload and
[attached instance](#attach-an-existing-namespace) as JSON. Metrics cover
attached instances as totals. Set `detailedMetrics = true;` in a template to
include each one. Alerts warn at 80% of a peer's `maxInstances` and when the
limit excludes an instance.
For each mesh, metrics count full and incremental reads of etcd, records read
and logins. Read times add up across concurrent requests. Alerts warn when
reads keep failing, are slow or take too much time in total, or when the
agent logs in often.

On a machine with a [telemetry collector](../telemetry/README.md), the unit
`idr-mesh-metrics` writes the same state as metrics every 30 seconds. They and
the journal of the mesh's own units, such as `idr-mesh-agent` and
`idr-mesh-netd`, make up the source `idr-mesh`. The addresses and UDP health
checks of the physical network have the source `idr-underlay`. The journal of the units that
the mesh runs for a workload, such as `idr-mesh-netns@<workload>`, is the
workload's.
The source declares the [dashboard](../telemetry/README.md#dashboards)
`workloads`, in the folder "Mesh", on its metrics and, where the routes take
them to a tenant of the Grafana, its logs.
