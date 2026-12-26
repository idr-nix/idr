## etcd

`modules.service.etcd` runs an etcd member. Set `idr.etcd.mode` to `"host"`
for members that start independently of the mesh, such as those that the mesh
itself uses, or to `"mesh"` for [mesh workloads](#mesh-members). For host
members, local gRPC proxies and declarative users and roles, the machine also
imports `modules.nixos.etcd`.

To start the mesh from one PC, follow the
[machine connectivity example](../connectivity/README.md). For remote
clients use [client groups](admission/README.md) and give their endpoints
to an [etcd gRPC proxy](etcd-proxy/README.md).

In a cluster, a member's unit is `active` once it has started locally,
even while it waits for quorum. Check
`etcdctl endpoint health` before you rely on it. Mesh clients only reach
members that are ready. If you override `settings.listen-metrics-urls`,
include an HTTP listener on `127.0.0.1`. Without it, a start waits for
quorum.

### Single member

A host member runs in a [network namespace](../network/README.md) of its own,
named `etcd-<cluster>@<name>`. Alone in its cluster, it needs no WireGuard
network, certificate or public address.

```nix
# In the role's NixOS module
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets.store.type = "zfs_fs";
  system.services.store = {
    imports = [top.inputs.idr.modules.service.etcd];
    idr.dataDirs.default = { path = "/p1/store"; requiredMount = true; };
    idr.etcd = {
      mode = "host";
      cluster = "main";
      name = "alpha";
      clusterToken = "application-etcd";
    };
    # Give a namespace of this machine access.
    idr.network.links.jobs.inbound.etcd = { proto = "tcp"; port = 2379; };
  };
  idr.etcd.clusters.main.rbac = {
    rootPassword = { sopsFile = ./etcd.enc.json; key = "root-password"; };
    users.application = {
      password = { sopsFile = ./etcd.enc.json; key = "application-password"; };
      roles = ["application"];
    };
    roles.application.permissions = [
      { target = "/application/"; prefix = true; access = "readwrite"; }
    ];
  };
};
```

Without a certificate the member serves plain HTTP on `clientPort` (2379)
inside its namespace. Only namespaces that you link with `inbound` reach it,
here as `http://[<address>]:2379` with the address from
`config.idr.network.addresses."etcd-main@alpha".ipv6`. The
[RBAC controller](#users-and-roles) without `endpoints` uses the same port.

Set a [certificate](#certificates-from-the-clusters-own-authority) to serve
HTTPS on `publicPort`. A member that also has private clients serves both and
needs distinct ports for them.

Give each member a dedicated [data directory](../systemd/README.md#data-directories-of-modular-services)
on persistent storage. Use a native ZFS dataset, as above, or a directory on
another filesystem. The member's data is in `<path>/data`. To bring data from
elsewhere, stop the member and move its `member` directory there. A member
refuses to start with a `member` directory directly in `<path>`.

### Cluster members

Run an odd number of voters, normally three, on separate hosts. This example
expands a running cluster from `alpha` to three members. The existing voter
`alpha` runs the [RBAC controller](#users-and-roles) and coordinates admission
of `beta` and `gamma`. Keep its data, cluster token and RBAC configuration.

On `alpha`, declare both new peers and name `alpha` as the coordinator.

```nix
idr.etcd = {
  privateNetwork = {
    listenPort = 61010;
    privKey = config.idr.secrets.etcd-wireguard-key;
    peers = [
      {
        endpoint = { address = "192.0.2.12"; port = 61010; };
        pubKey = "<beta WireGuard public key>";
        psk = config.idr.secrets.etcd-alpha-beta-psk;
        etcdPeers.main = ["beta"];
      }
      {
        endpoint = { address = "2001:db8::13"; port = 61010; };
        pubKey = "<gamma WireGuard public key>";
        psk = config.idr.secrets.etcd-alpha-gamma-psk;
        etcdPeers.main = ["gamma"];
      }
    ];
  };
};

system.services.store = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = { path = "/p1/store"; requiredMount = true; };
  idr.etcd = {
    mode = "host";
    cluster = "main";
    name = "alpha";
    membershipCoordinator = "alpha";
    initialClusterState = "existing";
    cert = config.idr.secrets.etcd-cert;
    certKey = config.idr.secrets.etcd-cert-key;
    clusterToken = "application-etcd";
    publicHostname = "etcd-alpha.example.com";
    publicPort = 2379;
    allowedIPs = ["192.0.2.0/24" "2001:db8::/64"];
    peers = { beta = {}; gamma = {}; };
    settings = { heartbeat-interval = 250; election-timeout = 2500; };
  };
};
```

The service name determines the unit, here `store.service`. WireGuard uses
`cluster` and `name` to derive the member's address.

The Raft WireGuard interface and the coordinator's admission socket stay in
`physical`. The [modular gRPC proxies](etcd-proxy/README.md) and members
each have a private namespace. IDR routes Raft traffic to the declared peers
over WireGuard and permits admission requests to the coordinator. Members
need no general internet route. For the example above,
inspect the member with `ip -n idr-etcd-main@alpha route show table all`
and WireGuard with `ip netns exec physical wg show idr-etcd-wg`.
For changing uplinks, set `idr.network.wireguardMTU.enable = true` on the
member machines to [adjust the MTU per peer](../network/README.md#adapt-wireguard-to-the-path-mtu).
Each cluster keeps its source address on the shared interface.

IDR publishes the HTTPS client port to `allowedIPs` and keeps local access
through loopback and the host's static addresses for `publicHostname`.
When `physical` shares the root namespace, routes and publications require
the nftables firewall with forward filtering, which IDR's base preset enables.

On `beta` and `gamma`, keep `membershipCoordinator = "alpha"` and
`initialClusterState = "existing"`. Give each its own name, fresh storage,
client hostname, certificate and WireGuard keys. List the other two members
as peers on each host. Use the same cluster name, `clusterToken`,
`heartbeat-interval` and `election-timeout` within a cluster, and the same
preshared key for each pair of hosts. The example's timings suit members with a
long round trip between them, such as in different regions; without them, etcd
uses 100 and 1000 milliseconds, as its
[tuning guide](https://etcd.io/docs/v3.7/tuning/#time-parameters) describes.

Deploy the hosts together. The coordinator admits one learner at a time and
promotes it once it has caught up. A second joining unit can be active
while the coordinator asks it to wait. Use `etcdctl member list` to check
which members are voting. Keep both voters online while expanding
from two to three. See [automatic expansion](#automatic-expansion) for details.

Every host member with `peers` must set `membershipCoordinator`. With
`initialClusterState = "new"`, all members bootstrap from matching peer lists
regardless of that value. You can name the coordinator from the start and
switch to `"existing"` after bootstrap. Set `membershipCoordinator` to `null`
to manage membership manually in an existing cluster.

Members retain about 24 hours of revision history; current values remain.
Configure the service's `idr.etcd.autoCompactionRetention`
(`"0"` disables compaction). A member stops accepting writes when its database
reaches `quotaBackendBytes`, 8 GiB by default.

Use `etcdctl watch --progress-notify` or the equivalent client option for idle
progress updates about every five seconds.

Use [IDR secret references](../secrets/README.md) for certificates and private
keys. `allowedIPs` controls access to the HTTPS client port. `settings` takes
etcd's other options by their
[command-line names](https://etcd.io/docs/v3.7/op-guide/configuration/)
without the leading `--`, and a secret for an option that takes a file.
The local proxies and RBAC controller cannot present client certificates.
Check clients on every machine before setting `trusted-ca-file` or enabling
`client-cert-auth`, which require them.

### Certificates from the cluster's own authority

Declare a [certificate authority](../idr/certs/README.md#certificate-authorities)
in `idr.certs`. Set `ca = true` and list the members' endpoint names in
`domains`. Set the service's `idr.etcd.ca` to
`top.config.idr.certs.<name>`. Omit `cert` and `certKey`.

```nix
# flake-module.nix
idr.certs."etcd-${(lib.importJSON ./meta.json).id}" = {
  sopsFile = ./etcd-ca.enc.json;
  domains = ["etcd-alpha.example.com" "etcd-beta.example.com" "etcd-gamma.example.com"];
  ca = true;
};

# nixos-module.nix
system.services.store.idr.etcd.ca = top.config.idr.certs."etcd-${(lib.importJSON ./meta.json).id}";
```

Each member issues its own certificate for `publicHostname` and renews it
daily without restarting. Set `certDays` to its validity in days (default 7,
minimum 3).

For each proxy and for `rbac`, set `caCert` to
`top.config.idr.certs.<name>.caCert`.

```nix
caCert = top.config.idr.certs."etcd-${(lib.importJSON ./meta.json).id}".caCert;
```

Run `idr-update-certs` to replace the authority after `renewAfter` days (default
90). Deploy to the members and to machines with proxies in any order or
together. Members keep running. Each proxy restarts when you deploy to its
machine and once more when every member has the new authority. Without a
deployment, a proxy keeps working through `crossCertificates` replacements
(default 4).

Whenever `caCert` changes, proxies and the RBAC controller keep trusting the
previous certificates until they can verify every endpoint with the new one
alone.

On a machine with a [telemetry collector](../telemetry/README.md), members that
issue their certificates and proxies with `caCert` write metrics. They and the
journal of the host helpers make up the source `idr-etcd`. Each member's
journal belongs to its modular service, here `store`.

NixOS 26.11 moves the default etcd package from 3.6 to 3.7. For an existing
cluster, verify that every member runs at least 3.6.11, take a snapshot, then
upgrade one member at a time and check cluster health between members.
See the [etcd 3.7 upgrade guide](https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/).

### Automatic expansion

The coordinator identifies each peer by its WireGuard address on TCP 1022.
Only the coordinator uses the RBAC password. Its RBAC controller needs a
reachable voting endpoint throughout the change. A joining member starts
with the live roster and requests promotion until etcd accepts it. After
promotion it can restart from disk with the coordinator offline.

Keep the whole data directory, including `data/idr-learner.json` during a join.
Retry an interrupted join with the same identity and data. If a learner
is abandoned, it can block other additions.

To move admission, choose another voter, set `membershipCoordinator` on
all members and move the cluster's `rbac` declaration and credentials to
that voter. Deploy together. Changing the coordinator alone leaves all
running members in place.

### Retire or replace a host member

Move admission first if retiring the coordinator. Stop the old member and
prevent it from returning with its old storage. Keep it declared as a peer
until you retire it. For example, retire `gamma` from `main` in the project's
development shell.

```console
$ idr-etcd-retire main gamma
```

The command connects over SSH to the cluster's RBAC controller, removes
the member by its live ID and reports the remaining members and endpoint
health. Use `--node <deploy-node>` to select the deployed coordinator.
`--force` allows a reachable member to be removed. The remaining voters
must still have quorum.

For a replacement, keep the peer declarations and start the member with
empty storage. It joins as a new learner. For permanent retirement, remove
its declarations from the machines. IDR never removes a member just because
it is unreachable or absent from Nix. Retire one member at a time and wait
for the cluster to recover between retirements. With manual membership, use
etcd's [runtime membership operations](https://etcd.io/docs/v3.7/op-guide/runtime-configuration/).

### Mesh members

Use an existing mesh for an application cluster. Run the etcd members
that provide the mesh itself as [host members](#cluster-members).

#### Identical VMs

For a new cluster, enable the same role on three VMs with fresh persistent
storage. The first three instances to enroll form the initial cluster.
Use a fresh `clusterToken` and a separate mesh ID for each cluster.

```nix
# In the application store role
system.services.app-store = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = {path = "/persist/app-store"; requiredMount = "/persist";};
  idr.mesh = {
    id = "aaaaaaaaaaaa";
    peers."aaaaaaaaaaaa".psk = {sopsFile = ./members.enc.json; key = "psk";};
    peers."bbbbbbbbbbbb" = {
      psk = {sopsFile = ./client.enc.json; key = "psk";};
      inbound.client = {proto = "tcp"; port = 2379;};
    };
  };
  idr.etcd = {
    mode = "mesh";
    initialMembers = 3;
    clusterToken = "app-store-1";
  };
};
```

Keep `initialMembers`, the token, peer URLs and the mesh's shared value
`etcd-members` for the life of the cluster. Instances generate persistent
names. Clients can use `http://aaaaaaaaaaaa.mesh:2379` to reach a ready
member. With automatic membership, the members reach one another on both
the peer and client ports. Without etcd authentication every service with
access to the client port can administer the cluster.

To expand, start more copies with fresh storage. Each joins a running
cluster as a non-voting learner, then requests promotion until etcd
confirms it has caught up. Reserve the key prefix `/idr/etcd/membership/`
for the lock that serializes additions. Check `etcdctl member list` from
an authorized client. An odd number of voters is usually preferable.

If etcd authentication is enabled, give the role an account allowed to
change membership. For HTTPS, use `membership.cacert` for a private CA
and `membership.cert` and `membership.key` for client certificates.

```nix
# In the same role, when etcd requires a password
system.services.app-store.idr.etcd.membership = {
  user = "root";
  password = {sopsFile = ./membership.enc.json; key = "password";};
};
```

An outage needs no membership change. To relocate a member, stop the old
VM and move its whole data directory, including `instance-name.json` and
`etcd-member.json`. If you set `idr.mesh.instanceName.path`, move that
file too. To retire a member permanently, stop it and run
`etcdctl member remove <id>` while a quorum remains. To replace a lost
member, fence the old VM, remove its membership and start a fresh copy.
This also applies to an abandoned learner, which can block another join.

#### Explicit membership

To assign names yourself, give three machines the same role, with
`memberName` set to `alpha`, `beta` and `gamma` respectively.

```nix
# In the role
system.services.app-store = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default.path = "/persist/app-store";
  idr.mesh = {
    id = "aaaaaaaaaaaa";
    instanceName = memberName;
    peers."aaaaaaaaaaaa".psk = {
      sopsFile = ./members.enc.json;
      key = "psk";
    };
    peers."bbbbbbbbbbbb" = {
      psk = { sopsFile = ./client.enc.json; key = "psk"; };
      inbound.client = { proto = "tcp"; port = 2379; };
    };
  };
  idr.etcd = {
    mode = "mesh";
    members = [ "alpha" "beta" "gamma" ];
    clusterToken = "app-store-1";
    initialClusterState = "new";
  };
};
```

Use one service ID and a fresh cluster token per cluster. The members allow
each other on `peerPort` (2380). The example also grants a client service
access to `clientPort` (2379). Import the
[peer module](../mesh/README.md) on the client and connect to
`http://alpha.aaaaaaaaaaaa.mesh:2379` and the corresponding names for
`beta` and `gamma`. The mesh encrypts the connections. By default every
workload granted the client port has full control of this cluster.

Mesh members accept the same `settings`, `autoCompactionRetention`
and `quotaBackendBytes` as host members. For HTTPS, supply `cert-file`
and `key-file` as secrets in `settings`. Use the `peer-` prefix for
peer TLS. Certificates must cover the advertised member names.

After formation, set `initialClusterState = "existing"` across the role.
Clustered members use rolling restarts. When a member's own mesh address
changes, it restarts to reconnect to its peers.
Keep the name and [data directory](../systemd/README.md#data-directories-of-modular-services)
together. To relocate a member, stop it, move its directory and start it
under its original name. Keep its entry in `members` during an outage.

Change live membership manually with
[etcdctl](https://etcd.io/docs/v3.7/op-guide/runtime-configuration/)
from an authorized workload. Add one member at a time with
`etcdctl member add delta --learner --peer-urls=http://delta.aaaaaaaaaaaa.mesh:2380`,
include `delta` in the role's `members`, start it with empty storage and
promote it with `etcdctl member promote <id>` once caught up. To retire
a member, remove it with `etcdctl member remove <id>`, disable its service
and drop its name from the list. To replace a lost member, fence the old
machine, retire the member and add a fresh one while a quorum remains.

### Users and roles

Configure RBAC on one host per cluster. For example:

```nix
idr.etcd.clusters.main.rbac = {
  endpoints = [
    { domain = "etcd-alpha.example.com"; }
    { domain = "etcd-beta.example.com"; }
    { domain = "etcd-gamma.example.com"; }
  ];
  rootPassword = config.idr.secrets.etcd-root-password;
  roles.application.permissions = [
    { target = "/application/"; prefix = true; access = "readwrite"; }
  ];
  users.application = {
    password = config.idr.secrets.etcd-application-password;
    roles = ["application"];
  };
};
```

Without `endpoints`, the controller joins the network namespace of the
cluster's host member on its machine and uses its private HTTP port. With
`endpoints`, it connects over HTTPS from `physical`.

When a host member has a membership coordinator or a local RBAC controller,
its private port admits clients only after etcd enables authentication.
With manual membership and a remote controller, set
`idr.etcd.awaitAuthentication = true` on the members. Restrict the public
HTTPS port to the controller's sources until authentication is enabled.

The controller enables authentication in a new cluster and applies user
passwords, role assignments, and permissions on deployment or secret changes.
It removes undeclared users and roles, except the built-in `root` account and
role.

A user's `password` can also be a
[secret source](../secrets/README.md#secrets-in-module-options), such as a
SOPS key in another machine's password file.

A new `rootPassword` changes the root password: the controller logs in with the
one that last worked, which it remembers until the machine reboots. After a
reboot straight into a new root password, set it once with
`etcdctl user passwd root`. Enable RBAC before allowing application clients to
connect.

A permission's `target` can be an exact key, a string with `prefix = true`, or
`{ from = "/first"; to = "/last"; }` for an inclusive start and exclusive end.
Without `to`, the range has no end.
`access` accepts `read`, `write`, or `readwrite` and defaults to `read`.

Endpoint ports default to `2379`. An endpoint's optional `ip` adds a local hosts
entry for its `domain`. Without it, the clients in `physical` resolve the
`domain` with the uplinks' DNS servers. For a private authority, set `caCert` to its public
certificate file. For an authority declared in `idr.certs`, use
`top.config.idr.certs.<name>.caCert`. Omit `caCert` to use system trust.

### Local proxy

For example, expose a cluster locally as `http://application.etcd.internal:1023`:

```nix
idr.etcd.proxy.application = {
  endpoints = [
    { domain = "etcd-alpha.example.com"; }
    { domain = "etcd-beta.example.com"; }
    { domain = "etcd-gamma.example.com"; }
  ];
};
```

The proxy binds to its own local IPv6 address and connects to the HTTPS
endpoints. Clients still supply their etcd credentials. The endpoint and
`caCert` options are the same as for RBAC; `extraArgs` accepts additional
`etcd grpc-proxy start` arguments. When a member's machine loses its power,
the proxy gives up its connection after 5 to 15 seconds and uses the other
members. A client whose watch that member served can get the watch canceled:
the client then watches again, from the revision after its last event.
