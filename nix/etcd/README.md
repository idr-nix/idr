## etcd

The etcd module provides cluster members connected through WireGuard, HTTPS
client endpoints, local gRPC proxies, and declarative users and roles.

### Cluster members

Configure an odd number of members, normally three, on separate hosts. For
example, this configures `alpha` in a cluster with `beta` and `gamma`:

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
  clusters.main.instances.alpha = {
    dataDir = "/p1/etcd-alpha";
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

Configure the other hosts with their own member names, certificates, WireGuard
keys, and peer lists. Use the same cluster name, `clusterToken`,
`heartbeat-interval` and `election-timeout` within a cluster, and the same
preshared key for each pair of hosts. The example's timings suit members with a
long round trip between them, such as in different regions; without them, etcd
uses 100 and 1000 milliseconds, as its
[tuning guide](https://etcd.io/docs/v3.7/tuning/#time-parameters) describes.

Create and mount the `dataDir` dataset in the machine configuration. The module
bind-mounts it into the member's private state directory and runs etcd with
`DynamicUser` and `StateDirectory`. See [persistent storage](../preset/README.md#persistent-data).

Members retain about 24 hours of revision history; current values remain.
Configure `clusters.<cluster>.instances.<name>.autoCompactionRetention`
(`"0"` disables compaction). A member stops accepting writes when its database
reaches `quotaBackendBytes`, 8 GiB by default.

Use `etcdctl watch --progress-notify` or the equivalent client option for idle
progress updates about every five seconds.

Use [IDR secret references](../secrets/README.md) for certificates and private
keys. `allowedIPs` controls access to the HTTPS client port. `settings` takes
etcd's other options by their
[command-line names](https://etcd.io/docs/v3.7/op-guide/configuration/)
without the leading `--`, and a secret for an option that takes a file.

### Certificates from the cluster's own authority

Declare a [certificate authority](../certs/README.md#certificate-authorities)
in `idr.certs`. Set `ca = true` and list the members' endpoint names in
`domains`. Set
`idr.etcd.clusters.<cluster>.instances.<member>.ca` to
`top.config.idr.certs.<name>`. Omit `cert` and `certKey`.

```nix
# flake-module.nix
idr.certs."etcd-${(lib.importJSON ./meta.json).id}" = {
  sopsFile = ./etcd-ca.enc.json;
  domains = ["etcd-alpha.example.com" "etcd-beta.example.com" "etcd-gamma.example.com"];
  ca = true;
};

# nixos-module.nix
idr.etcd.clusters.main.instances.alpha.ca = top.config.idr.certs."etcd-${(lib.importJSON ./meta.json).id}";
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

Set `idr.etcd.metrics.textfileDirectory` to the node exporter's textfile
directory. Only root may write to it. Configure these alerts.

- `idr_etcd_certificate_expiry_seconds - time() < 4 * 86400` means a member's
  certificate expires in less than four days. With the default `certDays`, the
  member has gone three days without issuing a certificate. Check its
  `idr-etcd-tls-issue-<cluster>@<member>` and
  `idr-etcd-tls-renew-<cluster>@<member>` units.
- `idr_etcd_trust_cross_certificates >= 3` means a proxy can verify a member
  only through three or more authority replacements. Deploy to the proxy's
  machine.
- `idr_etcd_trust_refused_endpoints > 0` means a proxy cannot verify a member
  with any certificate it trusts. Deploy to the proxy's machine.
- If `idr_etcd_trust_remembered > 0` holds for a day, a proxy still trusts a
  replaced authority because a member still uses it. Deploy the new authority
  to that member.

Start the configured members to bootstrap the cluster. Changing `peers` does
not update membership in an existing database; use etcd's
[runtime membership operations](https://etcd.io/docs/v3.7/op-guide/runtime-configuration/)
when adding or removing members.
For a member registered with `etcdctl member add`, set `initialClusterState = "existing"`.

NixOS 26.11 moves the default etcd package from 3.6 to 3.7. For an existing
cluster, verify that every member runs at least 3.6.11, take a snapshot, then
upgrade one member at a time and check cluster health between members.
See the [etcd 3.7 upgrade guide](https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/).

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
entry for its `domain`. For a private authority, set `caCert` to its public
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
`etcd grpc-proxy start` arguments.
