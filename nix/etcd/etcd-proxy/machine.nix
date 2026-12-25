# A service cannot declare the namespace that it joins.
top: {
  config,
  lib,
  ...
}: {
  key = toString ./machine.nix;
  config.idr.network.namespaces = lib.listToAttrs (top.idr-lib.concatMapServices (name: service:
    lib.optional (service ? idr.etcd.proxy.endpoints && service.idr.network.join == name) (lib.nameValuePair name {}))
  config.system.services);
}
