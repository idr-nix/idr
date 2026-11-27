# Timer and path units for modular services, alongside the services and sockets
# that nixpkgs provides: `systemd.timers.<name>` and `systemd.paths.<name>` of a
# service become the units `<service>-<name>`, and those of a sub-service also
# carry its name. A service also learns the name of its own unit.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  dash = before: after:
    if after == ""
    then before
    else if before == ""
    then after
    else "${before}-${after}";
  kinds = {
    timers = "timer";
    paths = "path";
  };
  # As nixpkgs names a service's units: by its path of names, without empty
  # ones.
  unitsModule = prefix: {name, ...}: let
    unit = dash prefix name;
  in {
    options.systemd =
      lib.mapAttrs (_: kind:
        mkOption {
          type = types.lazyAttrsOf types.deferredModule;
          default = {};
          description = "systemd ${kind} units, as in NixOS's `systemd.${kind}s`. `systemd.${kind}s.<name>` of the service `<service>` becomes `<service>-<name>.${kind}`, and starts `<service>-<name>.service`, which the service declares as `systemd.services.<name>`.";
        })
      kinds
      // {
        unitName = mkOption {
          type = types.str;
          default = unit;
          readOnly = true;
          internal = true;
          description = "The name of the service's own systemd unit, without `.service`.";
        };
      };
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(unitsModule unit)];
      });
    };
  };
  units = kind: prefix: service:
    lib.concatMapAttrs (name: module: {${dash prefix name} = {...}: {imports = [module];};}) service.systemd.${kind}
    // lib.concatMapAttrs (child: units kind (dash prefix child)) service.services;
in {
  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(unitsModule "")];
    });
  };

  config.systemd = lib.mapAttrs (kind: _: lib.concatMapAttrs (units kind) config.system.services) kinds;
}
