# The private network namespaces of connectivity servers, which only the
# machine can declare.
top: {
  config,
  lib,
  ...
}: {
  key = toString ./nixos-module.nix;
  imports = with top.self.modules.nixos; [network secrets systemd];

  idr.network.namespaces = lib.listToAttrs (top.idr-lib.concatMapServices (name: service:
    lib.optionals (service ? idr.connectivity.clients) (
      map (unit: lib.nameValuePair unit {})
      (lib.optional (service.idr.network.join == name) name
        ++ lib.optional (service.services.turn.idr.network.join == "${name}-turn") "${name}-turn")
    ))
  config.system.services);
}
