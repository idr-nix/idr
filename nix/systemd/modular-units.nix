# Timer and path units for modular services, alongside the services and sockets
# that nixpkgs provides: `systemd.timers.<name>` and `systemd.paths.<name>` of a
# service become the units `<service>-<name>`, and those of a sub-service also
# carry its name. A service also learns the name of its own unit.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  dash = top.idr-lib.serviceUnitName;
  kinds = {
    timers = "timer";
    paths = "path";
  };
  # As nixpkgs names a service's units: by its path of names, without empty
  # ones.
  unitsModule = prefix: {name, ...}: let
    unit = dash prefix name;
  in {
    # nixpkgs defaults the main service to Restart=always, which systemd
    # rejects for oneshots. Leave explicit restart policies in control.
    config.systemd.service = {options, ...}: let
      # Reading config.serviceConfig here would validate Restart recursively.
      settings = (lib.mergeDefinitions [] (types.lazyAttrsOf types.str) options.serviceConfig.definitionsWithLocations).mergedValue;
    in {
      serviceConfig.Restart = lib.mkOverride 999 (
        if settings.Type == "oneshot"
        then "no"
        else "always"
      );
    };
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
        reloadsFor = mkOption {
          type = types.listOf types.str;
          default = [];
          internal = true;
          description = "Names in `systemd.services` whose changed definition reloads the service's own unit, because its reload command replaces them.";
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
  triggers = prefix: service:
    {
      ${prefix} = lib.mkIf (service.systemd.reloadsFor != []) {
        reloadTriggers = map (name: config.systemd.units."${dash prefix name}.service".text) service.systemd.reloadsFor;
      };
    }
    // lib.concatMapAttrs (child: triggers (dash prefix child)) service.services;
in {
  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(unitsModule "")];
    });
  };

  config.systemd =
    lib.mapAttrs (kind: _: lib.concatMapAttrs (units kind) config.system.services) kinds
    // {services = lib.concatMapAttrs triggers config.system.services;};
}
