{
  top,
  environmentOptions,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  systemdServices = config.systemd.services;
  dash = top.idr-lib.serviceUnitName;
  kinds = {
    timers = "timer";
    paths = "path";
  };
  unitsModule = prefix: {
    name,
    config,
    options,
    ...
  }: let
    unit = dash prefix name;
  in {
    options.idr.systemd =
      environmentOptions
      // {
        hasEnvironment = mkOption {
          type = types.bool;
          internal = true;
          readOnly = true;
          # The merged values may themselves depend on the machine's list of secrets.
          default = lib.any (attrs: attrs != {}) options.idr.systemd.environment.definitions;
          description = "Whether this service declares environment variables for its main unit.";
        };
      };
    config.idr.secrets-used = lib.filter top.idr-lib.isSecret (lib.attrValues config.idr.systemd.environment);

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
        unit = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = systemdServices.${unit};
          description = "The service's main unit as evaluated in the machine's `systemd.services`.";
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

  config.idr.systemd.services = lib.mkMerge (top.idr-lib.concatMapServices (name: service:
    lib.optional service.idr.systemd.hasEnvironment {
      ${name} = {
        environment = lib.mapAttrs (_: value:
          if lib.isString value
          then lib.replaceStrings ["%"] ["%%"] value
          else value)
        service.idr.systemd.environment;
        reloadOnEnvironmentChange = lib.mkDefault service.idr.systemd.reloadOnEnvironmentChange;
      };
    })
  config.system.services);

  config.systemd =
    lib.mapAttrs (kind: _: lib.concatMapAttrs (units kind) config.system.services) kinds
    // {services = lib.concatMapAttrs triggers config.system.services;};
}
