{
  config,
  lib,
  pkgs,
  deferred,
  conditional,
  dependents,
}: let
  # A restart in its stop phase holds up any job ordered against it,
  # including starts of already active targets during a later switch.
  # Keep shutdown ordering and let the existing prepare unit order the
  # replacement after basic.target and sysinit.target. The drain companion's
  # stop hook also waits for units that such targets would hold up in turn.
  independent = {
    unitConfig.DefaultDependencies = false;
    requires = ["sysinit.target"];
    before = ["shutdown.target"];
    conflicts = ["shutdown.target"];
  };
  workloads = deferred // conditional;
  workload = name: service: let
    secrets = "idr-secrets-for-${name}";
    prerequisites =
      lib.optional config.idr.network.enable config.idr.network.prepareUnit
      ++ lib.optional (config.systemd.targets ? ${secrets}) "${secrets}.target";
  in {
    ${name} = {...}: {
      options.after = lib.mkOption {apply = lib.subtractLists prerequisites;};
      config = lib.mkIf (deferred ? ${name}) independent;
    };
    "idr-mesh-prepare@${name}" = {
      overrideStrategy = "asDropin";
      after = prerequisites;
      wants = prerequisites;
    };
    "idr-mesh-drain@${name}" = lib.mkIf service.rolling.enable {
      overrideStrategy = "asDropin";
      enableDefaultPath = false;
      # Switching back to synchronous restarts removes this drop-in.
      # The running invocation still needs its stop hook.
      unitConfig.X-StopOnRemoval = false;
    };
  };
  published = config.idr.network.publishedUnits;
  # Keep the ordinary ordering in the system. During a switch, only
  # override it for services whose jobs can outlive that switch.
  order = name: service: let
    before =
      lib.optional service.rolling.enable "idr-mesh-verify.service"
      ++ lib.optional (networked && !lib.elem name published) "idr-network-commit.service";
  in
    pkgs.writeTextDir "etc/systemd/system/${name}.service.d/idr-mesh-order.conf" ''
      [Unit]
      Before=${lib.concatStringsSep " " before}
    '';
  networked = config.idr.network.enable;
  awaited = lib.optionals networked (lib.subtractLists published config.idr.network.awaitedUnits);
  orderDependent = unit:
    pkgs.writeTextDir "etc/systemd/system/${unit}.service.d/idr-mesh-order.conf" ''
      [Unit]
      ${lib.optionalString (lib.elem unit awaited) "Before=idr-network-commit.service"}
    '';
in {
  inherit independent;
  packages = lib.mapAttrsToList order conditional ++ map orderDependent dependents;
  # The early generator directory takes precedence over /etc. Removing
  # the implicit ordering before a target still leaves its Wants intact.
  generators.idr-mesh-order = lib.mkIf (conditional != {} || dependents != []) (pkgs.writers.writeNu "idr-mesh-order" ''
    def main [normal: path, early: path, late: path] {
      let file = "/run/nixos/activation-no-wait-list"
      if not ($file | path exists) { return }
      for unit in (open --raw $file | lines) {
        let dropin = $"($unit).d/idr-mesh-order.conf"
        if ("/etc/systemd/system" | path join $dropin | path exists) {
          let path = $early | path join $dropin
          mkdir ($path | path dirname)
          "[Unit]\nDefaultDependencies=no\nRequires=sysinit.target\nBefore=shutdown.target\nConflicts=shutdown.target\n" | save $path
        }
      }
    }
  '');
  services =
    lib.concatMapAttrs workload workloads
    // lib.optionalAttrs (workloads != {} && networked) {
      # A direct port handoff needs the listener's startup and readiness.
      idr-network-commit = {...}: {
        options.after = lib.mkOption {
          apply =
            lib.subtractLists (map (name: "${name}.service")
              (lib.subtractLists published (lib.attrNames workloads ++ dependents)));
        };
      };
    };
}
