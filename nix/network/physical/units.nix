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
  separateHosts = enabled && (config.idr.network.enable or false);
  withHosts = unit:
    lib.mkMerge [
      service
      unit
      {
        serviceConfig.BindReadOnlyPaths = lib.mkIf separateHosts ["/etc/idr-network/views/physical:/etc/idr-network/views/root"];
      }
    ];
in {
  inherit enabled dependencies path separateHosts withHosts;
  uplinkRules = direction: rule: let
    logical = config.idr.network.physical.uplinks;
  in
    lib.concatStringsSep "\n" (["${direction}group 4271 ${rule}"]
      ++ lib.optional (logical != [])
      "${direction}name { ${lib.concatMapStringsSep ", " builtins.toJSON logical} } ${rule}");
  service = unit: lib.mkMerge [service unit];
  client = unit:
    lib.mkMerge [
      (withHosts unit)
      {serviceConfig.InaccessiblePaths = lib.mkIf (separateHosts && !config.services.resolved.enable) ["-/run/nscd"];}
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
