# Names that a member and its clients derive from the same coordinates.
top: let
  inherit (top.idr-lib) shortHash mkIPv6Segments;
in {
  # Two projects can choose the same names. The pinned member key
  # distinguishes their grants on a machine running both clients.
  connection = {
    cluster,
    member,
    group,
    publicKey,
    ...
  }: "etcd-${shortHash 24 (builtins.toJSON [cluster member group publicKey])}";
  # Each member has a /64 of its own, with its clients in it.
  address = cluster: member: "${mkIPv6Segments "fd" 4 (builtins.toJSON ["idr-etcd-clients" cluster member])}::1";
  # Interfaces of both kinds can share a namespace.
  serverInterface = cluster: member: "etcds-${shortHash 9 (builtins.toJSON [cluster member])}";
  clientPrefix = "etcdc-";
  clientInterface = cluster: member: "etcdc-${shortHash 9 (builtins.toJSON [cluster member])}";
}
