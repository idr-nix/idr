# What the collector needs of its machine: the state it keeps over a reset
# of the root filesystem, journals that outlast a sink outage, and the
# kernel symbols that its eBPF profiler reads.
top: {
  config,
  lib,
  options,
  ...
}: let
  # As nixpkgs names a service's units.
  dash = before: after:
    if after == ""
    then before
    else if before == ""
    then after
    else "${before}-${after}";
  # Services and sub-services that run the collector, by their units' names.
  collectors = prefix: name: service: let
    unit = dash prefix name;
  in
    lib.optional ((service.idr or {}) ? alloy) {inherit unit service;}
    ++ lib.concatLists (lib.mapAttrsToList (collectors unit) service.services);
  found = lib.concatLists (lib.mapAttrsToList (collectors "") config.system.services);
  # An enabled host alert would itself require a route for host metrics.
  # Follow the routes operators already use.
  hostMetrics = lib.any (collector:
    lib.any (sink: sink.kind == "mimir" && sink.id != null && lib.elem "metrics" (sink.received.host or []))
    (lib.attrValues collector.service.idr.alloy.sinks))
  found;
  # Without a data directory, the state stays where the collector keeps it.
  persisted = map (collector: collector.service.idr.stateDirectories.default) (lib.filter (collector: (collector.service.idr.dataDirs.default.path or null) == null && (collector.service.idr.stateDirectories.default or null) != null) found);
  storage = config.services.journald.settings.Journal.Storage or null;
  profiling = lib.filter (collector: collector.service.idr.alloy.ebpf.active or false) found;
  kptrRestrict = toString (config.boot.kernel.sysctl."kernel.kptr_restrict" or "");
  modularServices = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [
        {
          options.services = modularServices;
          config._module.args.alloyContainerJournals = config.idr.alloy.containerJournals;
        }
      ];
    });
  };
in {
  key = toString ./nixos-module.nix;

  options.system.services = modularServices;
  options.idr.alloy.containerJournals = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    default = {};
    internal = true;
    description = "Host directories that hold the journals of NixOS containers, by container name.";
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry.sources) {
      idr.telemetry.sources.host.alerts = lib.mapAttrs (group: rules: {
        rules = lib.mapAttrs (_: rule:
          lib.mapAttrsRecursive (_: lib.mkDefault) rule
          // {enable = lib.mkDefault (config.idr.telemetry.collecting && hostMetrics && (group != "idr-zfs" || config.boot.zfs.enabled));})
        rules;
      }) (import ./host-alerts.nix);
    })
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && persisted != []) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
          map (directory: {
            inherit directory;
            user = "root";
            group = "root";
            mode = "0700";
          })
          persisted;
      };
    })
    {
      assertions = [
        {
          assertion = found == [] || !(lib.elem storage ["volatile" "none"]);
          message = "The collector ${lib.concatMapStringsSep " and " (collector: collector.unit) found} reads logs from the journal, which holds them while a sink is down, also over a reboot: services.journald.settings.Journal.Storage must not be ${storage}.";
        }
        {
          assertion = profiling == [] || kptrRestrict != "2";
          message = "The eBPF profiler of the collector ${lib.concatMapStringsSep " and " (collector: collector.unit) profiling} reads the kernel's symbols, which boot.kernel.sysctl.\"kernel.kptr_restrict\" = 2 hides even from it: set it to 1, NixOS's default, or set idr.alloy.ebpf.enable = false on the collector's service.";
        }
      ];
    }
  ];
}
