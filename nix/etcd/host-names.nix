# What the machine provides for its host members, and what the members and the
# admission of further ones find it by.
{top}: rec {
  # Only privileged processes may bind it, so no local process can take over a
  # member's peer traffic while the member is down.
  peerPort = 1023;
  membershipPort = 1022;
  namespace = instance: "etcd-${instance.cluster}@${instance.name}";
  address = prefix: cluster: name: top.idr-lib.mkIPv6 prefix (builtins.toJSON [cluster name]);
  peerURL = address: "http://${top.idr-lib.normalizeHost address}:${toString peerPort}";
  # A group of its own for each member: others on the machine read no key of it.
  tlsGroup = name: "idr-etcd-tls-${top.idr-lib.shortHash 12 name}";
  tlsUnit = name: "idr-etcd-tls-issue-${name}";
  tlsState = name: "/var/lib/idr-etcd-tls/${name}";
  # Reaches a member's private port before its cluster has authentication.
  rbacGroup = "idr-etcd-rbac";
  serves = instance: rec {
    https = instance.ca != null || instance.cert != null || instance.certKey != null;
    # Without a certificate, it is the only way to reach the member. No link
    # leads to it unless a client's grant declares one.
    http = !https || (instance.clients or {}) != {};
  };
}
