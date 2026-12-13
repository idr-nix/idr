{
  lib,
  config,
  collectAll,
  declaredServices,
}: let
  inherit (lib) mkOption types;
  inherit (import ./workload.nix {inherit lib;}) workload;
  physical = import ../preset/network/units.nix {inherit lib config;};
  selected = collectAll (name: service: let
    net = service.idr.network;
  in
    lib.optionalAttrs (net != null) {${name} = net;});
  # Keep invalid placements out of the unit and telemetry definitions so
  # the assertion reports the conflict at its source.
  clients = lib.filterAttrs (name: _: !(declaredServices ? ${name})) selected;
  uplink = lib.filterAttrs (_: net: net.join == null && net.placement == "physical") clients;
  members = lib.filterAttrs (_: net: net.join != null) clients;
in {
  option = mkOption {
    default = null;
    description = "Network of the modular service's main unit. Leave unset to keep the service's own network configuration.";
    type = types.nullOr (types.submodule {
      options = {
        placement = mkOption {
          type = types.nullOr (types.enum ["root" "physical"]);
          default = null;
          description = "Use the machine's root network namespace or the one holding its uplinks. They coincide when the physical namespace is disabled.";
        };
        join = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Share a local mesh workload's network and DNS. Give its full systemd unit name without .service.";
        };
        confine = mkOption {
          type = types.bool;
          default = true;
          description = "Keep a joining unit in the workload's namespace. Disable for a program which creates namespaces of its own.";
        };
        restartOnAddressChange = mkOption {
          type = types.bool;
          default = false;
          description = "Restart this unit when running if its joined workload's own mesh IPv6 address changes.";
        };
        onResolversChange = mkOption {
          type = types.enum ["none" "reload" "restart"];
          default = "none";
          description = "How this unit picks up changes to the joined workload's resolver file.";
        };
      };
    });
  };
  joined =
    lib.mapAttrs (_: names: lib.genAttrs names (name: members.${name}))
    (lib.groupBy (name: members.${name}.join) (lib.attrNames members));

  module = {options, ...}: {
    assertions = lib.concatLists (lib.mapAttrsToList (name: net: [
        {
          assertion = !(declaredServices ? ${name});
          message = "${name} already owns a mesh namespace and cannot set idr.network.";
        }
        {
          assertion = (net.join == null) != (net.placement == null);
          message = "Set exactly one of idr.network.placement and idr.network.join for ${name}.";
        }
        {
          assertion = net.join == null || (config.idr.mesh.enable && declaredServices ? ${net.join} && config.systemd.services.${net.join}.enable);
          message = "idr.network.join of ${name} needs an enabled local mesh workload, got ${toString net.join}.";
        }
        {
          assertion =
            net.join
            != null
            || (net.placement == "physical" && physical.enabled)
            || (let
              unit = config.systemd.services.${name};
            in
              !(unit.serviceConfig ? NetworkNamespacePath) && !(lib.elem (unit.serviceConfig.PrivateNetwork or false) [true "true" "yes" "1" "on"]));
          message = "idr.network.placement of ${name} selects the root namespace but the unit requests a separate network.";
        }
        {
          assertion = net.join != null || (net.confine && !net.restartOnAddressChange && net.onResolversChange == "none");
          message = "idr.network.confine, restartOnAddressChange and onResolversChange apply only to a mesh join for ${name}.";
        }
      ])
      selected);
    systemd.services =
      lib.mapAttrs (_: _: physical.client {}) uplink
      // lib.mapAttrs (_: net: workload net.join net.confine []) members;
    idr = lib.optionalAttrs (options ? idr.telemetry) {
      telemetry.unitNamespaces = lib.mkIf physical.enabled (lib.mapAttrs' (name: _: lib.nameValuePair "${name}.service" physical.path) uplink);
    };
  };
}
