{
  config,
  lib,
  deferred,
}: let
  # A restart in its stop phase holds up any job ordered against it,
  # including starts of already active targets during a later switch.
  # Keep shutdown ordering and let the existing prepare unit order the
  # replacement after basic.target and sysinit.target.
  independent = {
    unitConfig.DefaultDependencies = false;
    requires = ["sysinit.target"];
    before = ["shutdown.target"];
    conflicts = ["shutdown.target"];
  };
  workload = name: _: let
    secrets = "idr-secrets-for-${name}";
    prerequisites =
      lib.optional config.idr.network.enable config.idr.network.prepareUnit
      ++ lib.optional (config.systemd.targets ? ${secrets}) "${secrets}.target";
  in {
    ${name} = {...}: {
      options.after = lib.mkOption {apply = lib.subtractLists prerequisites;};
      config = independent;
    };
    "idr-mesh-prepare@${name}" = {
      overrideStrategy = "asDropin";
      after = prerequisites;
      wants = prerequisites;
    };
    "idr-mesh-drain@${name}" = lib.recursiveUpdate independent {
      overrideStrategy = "asDropin";
      enableDefaultPath = false;
      # Switching back to synchronous restarts removes this drop-in.
      # The running invocation still needs its stop hook.
      unitConfig.X-StopOnRemoval = false;
    };
  };
in
  lib.concatMapAttrs workload deferred
  // lib.optionalAttrs (deferred != {} && config.idr.network.enable) {
    # A direct port handoff needs the listener's startup and readiness.
    idr-network-commit = {...}: {
      options.after = lib.mkOption {
        apply =
          lib.subtractLists (map (name: "${name}.service")
            (lib.subtractLists config.idr.network.publishedUnits (lib.attrNames deferred)));
      };
    };
  }
