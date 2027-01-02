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
quorum, host members restart without turns, and a
[telemetry collector](../telemetry/README.md) gets no metrics of the member.

### Single member

A host member runs in a [network namespace](../network/README.md) of its own,
named `etcd-<cluster>@<name>`. Alone in its cluster, it needs no WireGuard
network, certificate or public address.

```nix
# In the store role
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets."store-${meta.id}".type = "zfs_fs";
  system.services."store-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.etcd];
    idr.dataDirs.default = { path = "/p1/store-${meta.id}"; requiredMount = true; };
    idr.etcd = {
      mode = "host";
      cluster = "main";
      name = "alpha";
      clusterToken = "application-etcd";
    };
    # Give the jobs role's namespace on this machine access.
    idr.network.links."jobs-${top.self.idr.meta.roles.jobs.id}".inbound.etcd = { proto = "tcp"; port = 2379; };
  };
  idr.etcd.clusters.main.rbac = {
    rootPassword = {
      sopsFile = ./root.enc.json;
      key = "root-password";
      generate.password = {};
      rotate = null;
    };
    users.application = {
      password = {
        sopsFile = ./application.enc.json;
        key = "application-password";
        generate.password = {};
        rotate = null;
      };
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
# nix/machine/alpha/configuration.nix, with the store service in place of the
# role's above. Here meta is top.self.idr.meta.roles.store.
idr.secrets = let
  pair = file: {
    sopsFile = file;
    key = "psk";
    generate.wireguard.psk = true;
    rotate = null;
  };
in {
  "etcd-wireguard-key-${meta.id}" = {
    sopsFile = ./alpha-wireguard.enc.json;
    key = "identity";
    generate.wireguard = {};
    rotate = null;
  };
  "etcd-alpha-beta-psk-${meta.id}" = pair ./alpha-beta.enc.json;
  "etcd-alpha-gamma-psk-${meta.id}" = pair ./alpha-gamma.enc.json;
};
idr.etcd = {
  privateNetwork = {
    listenPort = 61010;
    privKey = config.idr.secrets."etcd-wireguard-key-${meta.id}";
    peers = let
      host = name: top.self.nixosConfigurations.${name}.config;
    in [
      {
        endpoint = (host "beta").idr.etcd.privateNetwork.endpoint // { address = "192.0.2.12"; };
        pubKey = (host "beta").idr.secrets."etcd-wireguard-key-${meta.id}".publicKey;
        psk = config.idr.secrets."etcd-alpha-beta-psk-${meta.id}";
        etcdPeers.main = ["beta"];
      }
      {
        endpoint = (host "gamma").idr.etcd.privateNetwork.endpoint // { address = "2001:db8::13"; };
        pubKey = (host "gamma").idr.secrets."etcd-wireguard-key-${meta.id}".publicKey;
        psk = config.idr.secrets."etcd-alpha-gamma-psk-${meta.id}";
        etcdPeers.main = ["gamma"];
      }
    ];
  };
};

system.services."store-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = { path = "/p1/store-${meta.id}"; requiredMount = true; };
  idr.etcd = {
    mode = "host";
    cluster = "main";
    name = "alpha";
    membershipCoordinator = "alpha";
    initialClusterState = "existing";
    cert = config.idr.secrets."etcd-cert-${meta.id}";
    certKey = config.idr.secrets."etcd-cert-key-${meta.id}";
    clusterToken = "application-etcd";
    publicHostname = "etcd-alpha.example.com";
    publicPort = 2379;
    allowedIPs = ["192.0.2.0/24" "2001:db8::/64"];
    peers = { beta = {}; gamma = {}; };
    settings = { heartbeat-interval = 250; election-timeout = 2500; };
  };
};
```

The service name determines the unit, here `store-<role-id>.service`.
WireGuard uses `cluster` and `name` to derive the member's address.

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

A pair of hosts that gets no answer at the `address` finds each other
through [machine connectivity](../connectivity/README.md), with the pair's
preshared key: on the local network for a host that
[advertises itself](../connectivity/lan/README.md), and as
[local or lab VMs](../connectivity/README.md#local-and-lab-vms) of one
workspace. A host's `endpoint` carries what the others need for that, so a
peer that is given an `address` and a `port` alone stays at them. Allow UDP
61009 between the hosts as well. A pair that answers at the `address` stays
there. A host that is given no `address` calls the others at theirs, which
then accept the WireGuard port from every source.

IDR publishes the HTTPS client port to `allowedIPs` and keeps local access
through loopback and the host's static addresses for `publicHostname`.
When `physical` shares the root namespace, routes and publications require
the nftables firewall with forward filtering, which IDR's base preset enables.

On `beta` and `gamma`, keep `membershipCoordinator = "alpha"` and
`initialClusterState = "existing"`. Give each its own name, fresh storage,
client hostname, certificate and WireGuard keys. List the other two members
as peers on each host. Use the same cluster name, `clusterToken`,
`heartbeat-interval` and `election-timeout` within a cluster, and the same
preshared key for each pair of hosts. Give only that pair the PSK's SOPS
file. Keep `rotate = null;` on both the private keys and these PSKs.
Each Raft link accepts only one key at a time.

The example's timings suit members with a long round trip between them,
such as in different regions. Without them, etcd uses 100 and 1000
milliseconds, as its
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

Host members of a cluster restart one at a time, so a change deployed to all
of them keeps the quorum, in whatever order the machines are deployed. A
member waits for its turn, and until enough others run to keep the quorum
without it, for at most a minute. A stop, a shutdown and a start do not
wait. Each member's machine answers the others about turns over WireGuard on
TCP 1021. One that does not answer for ten seconds is left out. Each member's
journal says how long it waited and why it went on.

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

Use a [private authority](../idr/certs/README.md#certificate-authorities)
to issue each member's certificate in the project. Keep its signing key
with the operators: create a role for the authority with
`idr-mk-role etcd-ca` and enable it on no machine. Only the members of its
group can then decrypt the key. Each member reads its own key file, and
clients receive only public trust.

```nix
# nix/role/etcd-ca/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.etcd-ca;
  members = ["alpha" "beta" "gamma"];
  domain = name: "etcd-${name}.example.com";
  ca = config.idr.secrets."etcd-${meta.id}";
in {
  # ... generated metadata and module
  idr.secrets = {
    "etcd-${meta.id}" = {
      sopsFile = ./etcd-ca.enc.json;
      generate.ca = {
        domains = map domain members;
        crossCertificates = 4;
      };
    };
    "next-etcd-${meta.id}".nextOf = ca;
  } // lib.listToAttrs (map (name: lib.nameValuePair "etcd-${meta.id}-${name}" {
    sopsFile = ./. + "/etcd-${name}.enc.json";
    generate.certificate = {
      issuer = ca;
      subjectAltNames.dns = [ (domain name) ];
    };
  }) members);
}
```

In the store role, provide the two secrets in the cluster example. On a
machine with a proxy or a remote RBAC controller, give it the authority's
`caBundle`.

```nix
# nix/role/store/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.store;
  cfg = config.idr.roles.${meta.name};
  s = top.config.idr.secrets;
  ca = top.self.idr.meta.roles.etcd-ca.id;
  name = config.system.services."store-${meta.id}".idr.etcd.name;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.secrets = {
      "etcd-cert-key-${meta.id}" = s."etcd-${ca}-${name}";
      "etcd-cert-${meta.id}".chainOf = config.idr.secrets."etcd-cert-key-${meta.id}";
    };
  };
}
```

Run `idr-update-certs` and deploy members and clients in any order within
24 hours. Members read the new certificate on each handshake. Proxies
restart for a new trust bundle. Even a new proxy can verify credentials
issued before the rotation. A forced authority replacement cuts earlier
trust immediately on updated clients and can interrupt access.

For daily issuance on the member itself, give `idr.etcd.ca` the
generated authority's `certificate` attribute and omit `cert` and
`certKey`. Only use this mode on machines authorized to sign. Set
`certDays` for the local certificate's validity (default 7, minimum 3).
Before you add or rename such a member, make sure that the authority
permits its `publicHostname`: where the authority's `domains` are
limited, add the name and run `idr-update-certs`. Otherwise its
deployment fails: a member that has a certificate keeps it until it
expires, and a member without one does not start. In the issuing
project, IDR retains the public authorities for at least `certDays` plus
three days, including the 24-hour rollout. With the defaults, this is
ten days. If members live in another project, set
`generate.ca.retainFor` in the issuing project to cover their lifetimes
and rollout. The member serves the issuer's published chain. For a bare
authority file, `idr.etcd.crossCertificates` controls how many previous
authorities a member signs back to locally (default 4).

On a machine with a [telemetry collector](../telemetry/README.md), members that
issue their certificates and proxies with `caBundle` or `caCert` write metrics. They and the
journal of the host helpers make up the source `idr-etcd`. Each member's
journal and [etcd's own metrics](https://etcd.io/docs/v3.7/metrics/) belong to
its modular service, here `store-<role-id>`, also for
[mesh members](#mesh-members). Its alert group `idr-etcd-member` reports a
member that is down or without a leader, frequent leader changes, sustained
disk latency, individual log writes that stall, a high rate of logins and a
database near its quota.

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
Use a fresh `clusterToken` and a separate mesh ID for each cluster. The
roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/app-store/flake-module.nix
idr.meta.roles.app-store.appStoreId = "aaaaaaaaaaaa";

# nix/role/app/flake-module.nix
idr.meta.roles.app.appId = "bbbbbbbbbbbb";
```

```nix
# In the app-store role
system.services."app-store-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = {path = "/persist/app-store-${meta.id}"; requiredMount = "/persist";};
  idr.mesh = {
    id = meta.appStoreId;
    peers.${meta.appStoreId}.psk = {
      sopsFile = ./members.enc.json;
      key = "psk";
      generate.wireguard.psk = true;
    };
    peers.${top.self.idr.meta.roles.app.appId} = {
      psk = {sopsFile = ./client.enc.json; key = "psk"; generate.wireguard.psk = true;};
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

Keep `initialMembers`, the token and peer URLs for the life of the cluster.
Each member keeps the founding tickets with its data so it can restore the
mesh's `etcd-members` value after losing mesh state. Instances generate persistent
names. Clients can use `http://<id>.mesh:2379`, with the store's mesh ID, to
reach a ready member. With automatic membership, the members reach one
another on both the peer and client ports. Without etcd authentication every
service with access to the client port can administer the cluster.

To expand, start more copies with fresh storage. Each joins a running
cluster as a non-voting learner, then requests promotion until etcd
confirms it has caught up. Reserve the key prefix `/idr/etcd/membership/`
for the lock that serializes additions. Check `etcdctl member list` from
an authorized client. An odd number of voters is usually preferable.

If etcd authentication is enabled, give the role an account allowed to
change membership. For HTTPS, use `membership.cacert` for a private CA
and `membership.cert` and `membership.key` for client certificates.

```nix
# In the app-store service, when etcd requires a password
idr.etcd.membership = {
  user = "root";
  password = {
    sopsFile = ./membership.enc.json;
    key = "password";
    generate.password = {};
    rotate = null;
  };
};
```

With mutual TLS, give the member a client credential matching its etcd
account. Here `issuer` is the role's `generate.ca` declaration. The
membership client and the HTTPS server trust the same bundle.

```nix
# In the app-store service. Here config is the machine's.
idr.etcd.membership = let
  issuer = top.config.idr.secrets."etcd-${meta.id}";
in {
  cacert = issuer.certificate.caBundle;
  key = {
    sopsFile = ./membership-tls.enc.json;
    key = "membership";
    generate.certificate = {
      inherit issuer;
      commonName = "membership";
      usages = ["client"];
    };
  };
  cert.chainOf = config.system.services."app-store-${meta.id}".idr.etcd.membership.key;
};
```

An outage needs no membership change. To relocate a member, stop the old
VM and move its whole data directory, including `instance-name.json` and
`etcd-member.json`. If you set `idr.mesh.instanceName.path`, move that
file too. To retire a member permanently, stop it and run
`etcdctl member remove <member-id>` while a quorum remains. To replace a lost
member, fence the old VM, remove its membership and start a fresh copy.
This also applies to an abandoned learner, which can block another join.

#### Explicit membership

To assign names yourself, give the role a `memberName` option. Enable the
role on three machines and set it to `alpha`, `beta` and `gamma`.

```nix
# In the app-store role, in place of the service above
system.services."app-store-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default.path = "/persist/app-store-${meta.id}";
  idr.mesh = {
    id = meta.appStoreId;
    instanceName = cfg.memberName;
    peers.${meta.appStoreId}.psk = {
      sopsFile = ./members.enc.json;
      key = "psk";
      generate.wireguard.psk = true;
    };
    peers.${top.self.idr.meta.roles.app.appId} = {
      psk = {sopsFile = ./client.enc.json; key = "psk"; generate.wireguard.psk = true;};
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
`http://alpha.<id>.mesh:2379`, with the store's mesh ID, and the
corresponding names for `beta` and `gamma`. The mesh encrypts the
connections. By default every workload granted the client port has full
control of this cluster.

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
`etcdctl member add delta --learner --peer-urls=http://delta.<id>.mesh:2380`,
include `delta` in the role's `members`, start it with empty storage and
promote it with `etcdctl member promote <member-id>` once caught up. The deployment
that starts it can wait for that promotion, so do not wait for the
deployment first, and check with `etcdctl member list` that the member
votes before the next change. To retire
a member, remove it with `etcdctl member remove <member-id>`, disable its service
and drop its name from the list. To replace a lost member, fence the old
machine, retire the member and add a fresh one while a quorum remains.

### Users and roles

Configure RBAC on one host per cluster. For example:

```nix
# In the store role
idr.etcd.clusters.main.rbac = {
  caBundle = top.config.idr.secrets."etcd-${top.self.idr.meta.roles.etcd-ca.id}".certificate.caBundle;
  endpoints = [
    { domain = "etcd-alpha.example.com"; }
    { domain = "etcd-beta.example.com"; }
    { domain = "etcd-gamma.example.com"; }
  ];
  rootPassword = {sopsFile = ./root.enc.json; key = "root-password"; generate.password = {}; rotate = null;};
  roles.application.permissions = [
    { target = "/application/"; prefix = true; access = "readwrite"; }
  ];
  users.application = {
    password = {sopsFile = ./application.enc.json; key = "application-password"; generate.password = {}; rotate = null;};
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
role. With [signed mesh access](../mesh/README.md#signed-access), the
same unit also watches for machine declarations. It updates enrolled
roles as each declaration arrives. The controller does not need a new
deployment for changes to an enrolled machine's workloads.

A user's `password` can also be a
[secret source](../secrets/README.md#secrets-in-module-options), such as a
SOPS key in another machine's password file. For clients that can use a
second login, set `overlap.name` on the user. That login has the same
roles and keeps the previous password for `overlap.retainFor` seconds.
The [mesh](../../docs/mesh-operations.md#rotate-a-mesh-agents-etcd-password)
sets this up for SOPS passwords. Set `rotate = null` on a generated
password for a client with only one login.

Enable RBAC before allowing application clients to connect. To rotate
`rootPassword`, change its value and deploy once. As soon as etcd accepts
the change, the old password stops working.

For a secret that you keep in SOPS yourself, the controller's machine
[keeps the previous value for a day](../secrets/README.md#keep-the-previous-value-during-rotation)
after the change, even across a reboot. Keep the same secret name and rotate
on a machine that already has the old value. For a password in a file that
IDR does not manage, rotate on the running machine while the controller
still remembers the password it last used.

A permission's `target` can be an exact key, a string with `prefix = true`, or
`{ from = "/first"; to = "/last"; }` for an inclusive start and exclusive end.
Without `to`, the range has no end.
`access` accepts `read`, `write`, or `readwrite` and defaults to `read`.

Endpoint ports default to `2379`. An endpoint's optional `ip` adds a local hosts
entry for its `domain`. Without it, the clients in `physical` resolve the
`domain` with the uplinks' DNS servers. With `caBundle` the controller trusts
exactly the published bundle. For a single CA file use `caCert` instead.
The controller then keeps earlier authorities until it can verify every
endpoint with the new one. Omit both to use system trust.

### Local proxy

For example, expose a cluster locally as
`http://application.etcd.internal:1023`:

```nix
# nix/machine/<name>/configuration.nix
idr.etcd.proxy.application = {
  caBundle = top.config.idr.secrets."etcd-${top.self.idr.meta.roles.etcd-ca.id}".certificate.caBundle;
  endpoints = [
    { domain = "etcd-alpha.example.com"; }
    { domain = "etcd-beta.example.com"; }
    { domain = "etcd-gamma.example.com"; }
  ];
};
```

The proxy binds to its own local IPv6 address and connects to the HTTPS
endpoints. Clients still supply their etcd credentials. The `endpoints`, `caBundle` and
`caCert` options work as for RBAC. `extraArgs` accepts additional
`etcd grpc-proxy start` arguments. When a member's machine loses its power,
the proxy gives up its connection after 5 to 15 seconds and uses the other
members. A client whose watch that member served can get the watch canceled:
the client then watches again, from the revision after its last event.
