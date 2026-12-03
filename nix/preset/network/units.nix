{
  config,
  lib,
}: let
  enabled = config.idr.network.physical.enable or false;
  dependencies = lib.optionalAttrs enabled {
    after = ["idr-physical-netns.service"];
    requires = ["idr-physical-netns.service"];
  };
  service = dependencies // lib.optionalAttrs enabled {serviceConfig.NetworkNamespacePath = path;};
  path = "/run/netns/physical";
in {
  inherit enabled dependencies path;
  uplinkRules = direction: rule: let
    logical = config.idr.network.physical.uplinks;
  in
    lib.concatStringsSep "\n" (["${direction}group 4271 ${rule}"]
      ++ lib.optional (logical != [])
      "${direction}name { ${lib.concatMapStringsSep ", " builtins.toJSON logical} } ${rule}");
  service = unit: lib.mkMerge [service unit];
  client = unit:
    lib.mkMerge [
      unit
      service
      (lib.optionalAttrs (enabled && config.services.resolved.enable) {
        wants = ["idr-physical-resolved.service"];
        after = ["idr-physical-resolved.service"];
        serviceConfig = {
          BindReadOnlyPaths = ["/run/idr-physical/resolve:/run/systemd/resolve"];
          InaccessiblePaths = ["-/run/nscd"];
        };
      })
    ];
  socket = unit: lib.mkMerge [unit dependencies (lib.optionalAttrs enabled {socketConfig.NetworkNamespacePath = path;})];
}
