# How a workload's mesh resolver treats a name, for modules that decide
# which names leave the mesh through an egress.
{lib}: rec {
  # Whether the resolver keeps a name in the mesh, given some of the
  # workload's `idr.mesh.peers`: a name below `mesh`, which the mesh gives
  # its services, or one that a peer's `names` hold, exactly or under a
  # `*.` wildcard.
  inMesh = peers: host:
    lib.hasSuffix ".mesh" host
    || lib.any (name: name == host || (lib.hasPrefix "*." name && lib.hasSuffix (lib.removePrefix "*" name) host))
    (lib.concatMap (peer: peer.names) (lib.attrValues peers));

  # `host:port` of an http or https URL; null for another value, or for an
  # address, which is no name that could lead to an egress.
  hostOf = url: let
    parts = builtins.match "(https?)://([^/?#@]*@)?([A-Za-z0-9.-]+)(:([0-9]+))?([/?#].*)?" url;
    host = lib.toLower (lib.removeSuffix "." (lib.elemAt parts 2));
    port =
      if lib.elemAt parts 4 != null
      then lib.elemAt parts 4
      else if lib.elemAt parts 0 == "https"
      then "443"
      else "80";
  in
    if !(lib.isString url) || parts == null || builtins.match "[0-9.]+" host != null
    then null
    else "${host}:${port}";

  # The `host:port` of each URL that a workload reaches through the egress of
  # the gateway with mesh ID `gatewayId`, as
  # `idr.envoy.gateways.<name>.egress.hosts` takes them: those that none of
  # its other `idr.mesh.peers` keeps in the mesh.
  egressHosts = peers: gatewayId: urls: let
    others = removeAttrs peers [gatewayId];
  in
    lib.filter (host: host != null && !(inMesh others (lib.head (lib.splitString ":" host)))) (lib.unique (map hostOf urls));
}
