top: {
  config,
  options,
  lib,
  pkgs,
  ...
}: let
  services = top.idr-lib.concatMapServices (name: svc:
    lib.optional (svc.idr ? kubernetes-drain) (let
      c = svc.idr.kubernetes-drain;
    in {
      inherit name;
      inherit (c) kubeletUnit cniUnit cniLifetime runtimeUnit runtimeSocket runtimeFile identityFile readyCheck;
      inherit (c.rolling) timeoutSeconds shutdownWaitSeconds;
      # Older generations read this inventory during a rollback.
      wait = c.rolling.wait != 0;
      waitSeconds = c.rolling.wait;
      inherit (c) capabilities releaseChecks restageChecks versionCheck staticPods;
      bundle = c.rolling.selection;
      bindingFile =
        if c.rolling.enable
        then c.enrollment.bindingFile
        else "";
      client =
        if c.rolling.enable
        then c.controller // {inherit (c.enrollment) signDrain;}
        else null;
    }))
  config.system.services;
  # Nanoseconds of a non-negative duration as kubelet parses it, or null.
  nanoseconds = duration: let
    text = toString duration;
    unit = "(ns|us|µs|μs|ms|s|m|h)";
    scales = {
      ns = 1;
      us = 1000;
      "µs" = 1000;
      "μs" = 1000;
      ms = 1000000;
      s = 1000000000;
      m = 60000000000;
      h = 3600000000000;
    };
    number = digits:
      if digits == ""
      then 0
      else lib.toIntBase10 digits;
    # Like kubelet, keep the fraction to whole nanoseconds, and avoid overflow.
    term = t: let
      fraction = lib.substring 1 9 (toString (builtins.elemAt t 1));
      power = lib.foldl' (p: _: p * 10) 1 (lib.stringToCharacters fraction);
      scale = scales.${builtins.elemAt t 2};
    in
      number (builtins.elemAt t 0)
      * scale
      + (
        if lib.mod scale power == 0
        then number fraction * (scale / power)
        else number fraction * scale / power
      );
  in
    if builtins.match "[+]?(0|(([0-9]+([.][0-9]*)?|[.][0-9]+)${unit})+)" text == null
    then null
    else lib.foldl' (sum: t: sum + term t) 0 (lib.filter lib.isList (builtins.split "([0-9]*)([.][0-9]*)?${unit}" text));
  # Graceful shutdown of the workers' kubelets.
  shutdowns = top.idr-lib.concatMapServices (name: svc:
    lib.optional (svc.idr ? kubernetes-drain) (let
      settings = (svc.services.kubelet.idr.kubelet or {}).settings or {};
      period = settings.shutdownGracePeriod or "0s";
      critical = settings.shutdownGracePeriodCriticalPods or "0s";
      byPriority = settings.shutdownGracePeriodByPodPriority or [];
      length = nanoseconds period;
    in {
      inherit name period critical byPriority length;
      needsPolkit = !svc.idr.kubernetes-drain.rolling.enable && (svc.idr.kubernetes-node.isolation or null) == "userNamespace" && (settings.featureGates.GracefulNodeShutdown or true);
      inherit (svc.idr.kubernetes-drain) kubeletUnit;
      criticalLength = nanoseconds critical;
      # The inhibitor delay that kubelet asks logind for, rounded up to whole
      # seconds.
      requested =
        if byPriority != []
        then lib.foldl' (sum: p: sum + (p.shutdownGracePeriodSeconds or 0)) 0 byPriority
        else if length == null
        then null
        else (length + 999999999) / 1000000000;
    }))
  config.system.services;
  longestShutdown = lib.foldl' lib.max 0 (map (s: s.requested) (lib.filter (s: s.requested != null) shutdowns));
  # The host sees a user namespace's root as an unprivileged user.
  # Logind needs polkit to grant it a shutdown delay.
  delayedKubelets = map (s: s.kubeletUnit) (lib.filter (s: s.needsPolkit && s.requested != null && s.requested > 0) shutdowns);
  drained = lib.filter (worker: worker.client != null) services;
  # A shutdown waits for the host lock, then for each cluster's turn, its
  # drain and a cancel of it, and the stop of its workers.
  longestDrain =
    lib.foldl' builtins.add (lib.foldl' lib.max 0 (map (worker: worker.shutdownWaitSeconds) drained))
    (map (worker: worker.shutdownWaitSeconds + 2 * worker.timeoutSeconds + 120) drained);
  inhibitDelay = lib.max longestShutdown longestDrain;
  cfg = config.idr.kubernetes-drain;
  retire = lib.filterAttrs (_: names: names != []) cfg.retire;
  removed = removeAttrs retire (map (worker: worker.name) drained);
  # The switch runs between the drain and recovery. Its jobs can overlap.
  # Afterwards the worker starts the deferred jobs one by one. A publisher's
  # switch timeout already includes the publisher itself.
  rolling = config.idr.mesh.rollingActivationSeconds or null;
  switchTime = lib.foldl' lib.max (lib.defaultTo 0 rolling) cfg.switchTimeouts;
  recoveryTime = lib.foldl' builtins.add 0 (map (name:
    config.systemd.services.${lib.removeSuffix ".service" name}.serviceConfig.TimeoutStartSec)
  cfg.postRecoveryWaits);
  inventory = pkgs.writeText "idr-kubernetes-drain.json" (builtins.toJSON {
    version = 1;
    workers = services;
    inherit retire;
    inherit (cfg) preDrainChecks postRecoveryUnits postRecoveryWaits;
  });
  exe = lib.getExe (pkgs.callPackage ./. {});
  program =
    pkgs.runCommand "idr-kubernetes-drain" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-kubernetes-drain";
    } ''
      makeWrapper ${exe} "$out/bin/idr-kubernetes-drain" \
        --prefix PATH : ${lib.makeBinPath [config.systemd.package pkgs.cri-tools (pkgs.callPackage ../systemd/mounts {})]}
    '';
  cli = lib.getExe program;
  inherit (import ./worker-service.nix top) state roots maintenance recovery;
in {
  imports = [top.self.modules.nixos.deploy];
  options.idr.kubernetes-drain.retire = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf (lib.types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?"));
    default = {};
    example.pool = ["x7k2.222222222222.mesh"];
    description = "Node names to retire for good, by worker service name. A deployment drains a matching worker and keeps it closed even if the deployment removes its service. Machines in a pool can share the list.";
  };
  options.idr.kubernetes-drain.preDrainChecks = lib.mkOption {
    type = lib.types.listOf (lib.types.nonEmptyListOf lib.types.str);
    default = [];
    internal = true;
    description = "Read-only checks of the incoming generation to run before moving Pods for a switch or retirement. The switch repeats them under its own lock.";
  };
  options.idr.kubernetes-drain.switchTimeouts = lib.mkOption {
    type = lib.types.listOf lib.types.ints.unsigned;
    default = [];
    internal = true;
    description = "Seconds for each independent wait during the system switch, excluding jobs deferred until the workers return.";
  };
  options.idr.kubernetes-drain.postRecoveryUnits = lib.mkOption {
    type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_.@:-]+[.]service");
    default = [];
    internal = true;
    description = "Host publishers to restart after releasing a synchronous worker turn.";
  };
  options.idr.kubernetes-drain.postRecoveryWaits = lib.mkOption {
    type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_.@:-]+[.]service");
    default = [];
    internal = true;
    description = "Units that a deployment waits for after a synchronous worker turn, without holding up further maintenance. They skip themselves while the publishers are held.";
  };
  config = lib.mkMerge [
    {
      # Retain this guard on the last worker's removal.
      system.preSwitchChecks.idr-kubernetes-drain = ''
        if [ -e /run/current-system/etc/idr-kubernetes-drain.json ]; then
          /run/current-system/sw/bin/idr-kubernetes-drain check "$1" "$2"
        fi
      '';
    }
    # Also to retire a worker in the deployment that removes the last one.
    (lib.mkIf (services != [] || retire != {}) (lib.mkMerge [
      {
        environment.systemPackages = [program];
        warnings =
          lib.optional (delayedKubelets != [] && !config.security.polkit.enable)
          "Without polkit, logind cannot grant a shutdown delay to ${lib.concatStringsSep ", " delayedKubelets}. Use the drain controller or set security.polkit.enable = true on the host. To accept abrupt shutdown, set both kubelet shutdown grace periods to 0s and leave shutdownGracePeriodByPodPriority empty.";
        assertions =
          lib.concatMap (s: [
            {
              assertion = s.length != null && s.criticalLength != null;
              message = "Give the shutdownGracePeriod and shutdownGracePeriodCriticalPods of worker ${s.name} as non-negative durations that kubelet reads, such as 1m30s, not ${builtins.toJSON s.period} and ${builtins.toJSON s.critical}.";
            }
            {
              assertion = s.length == null || s.criticalLength == null || s.criticalLength <= s.length;
              message = "Kubelet refuses the shutdownGracePeriodCriticalPods of worker ${s.name}, ${s.critical}, because it exceeds its shutdownGracePeriod, ${s.period}. Set both; kubernetes-drain sets 20s and 60s by default on workers without a controller.";
            }
            {
              assertion = s.byPriority == [] || (s.length == 0 && s.criticalLength == 0);
              message = "Worker ${s.name} sets shutdownGracePeriodByPodPriority. Kubelet requires its shutdownGracePeriod and shutdownGracePeriodCriticalPods to be 0s then; kubernetes-drain sets 60s and 20s by default on workers without a controller.";
            }
          ])
          shutdowns;
        # Logind waits this long for a drain at shutdown, and for kubelets,
        # which would otherwise rewrite its configuration.
        services.logind.settings.Login.InhibitDelayMaxSec = lib.mkIf (inhibitDelay > 0) inhibitDelay;
        # A turn can take timeoutSeconds each to start, drain and return, and
        # one activation can take a turn for each worker. A retirement takes
        # one too, also of a worker whose service the deployment removes:
        # count it with the default rolling.timeoutSeconds. The activation can
        # also wait for a turn to stage volumes again that holds the host lock,
        # and end the turn of a shutdown first, which starts and returns, or
        # wait while the timer ends an abandoned one.
        idr.deploy.minimumActivationTimeout = lib.mkIf (drained != [] || retire != {}) (
          (
            if rolling == null
            then 60
            else 120
          )
          + switchTime
          + recoveryTime
          + 3 * (lib.foldl' builtins.add 0 (map (worker: worker.timeoutSeconds) drained) + lib.length (lib.attrNames removed) * (import ./timeout.nix))
          + lib.foldl' lib.max 0 (map (worker: worker.timeoutSeconds) (lib.filter (worker: worker.restageChecks != []) drained))
          + 2 * lib.foldl' lib.max 0 (map (worker: worker.timeoutSeconds) drained)
        );
        environment.etc."idr-kubernetes-drain.json".source = inventory;
        systemd.timers.idr-kubernetes-drain-forgotten = lib.mkIf (drained != []) {
          wantedBy = ["timers.target"];
          timerConfig = {
            OnActiveSec = "15min";
            OnUnitInactiveSec = "15min";
            RandomizedDelaySec = "5min";
          };
        };
        systemd.tmpfiles.rules = [
          "d ${state} 0700 root root -"
          "d /run/idr-kubernetes-drain 0755 root root -"
          "f /run/idr-kubernetes-drain.lock 0600 root root -"
          "d ${roots}-previous 0700 root root -"
          "d ${roots} 0711 root root -"
        ];
        systemd.services =
          {
            # Logind reads the delay only at its start or reload. It reloads
            # for any change of its unit.
            systemd-logind.restartTriggers = [(toString inhibitDelay)];
            idr-kubernetes-drain-boot = {
              description = "Restore suspended Kubernetes publishers";
              unitConfig = {
                DefaultDependencies = false;
                RequiresMountsFor = state;
              };
              wantedBy = ["sysinit.target"];
              before = ["basic.target"];
              after = ["local-fs.target" "systemd-tmpfiles-setup.service"];
              restartIfChanged = false;
              serviceConfig = top.idr-lib.hardening.service {
                DynamicUser = false;
                PrivateNetwork = true;
                RestrictAddressFamilies = ["none"];
                ReadWritePaths = ["/run/idr-kubernetes-drain"];
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${cli} restore-gate";
              };
            };
            # Waits for the host lock and for kubelets that can wait for their
            # API, so a deployment must not wait for it. A target is ordered
            # after each unit with default dependencies that it wants.
            idr-kubernetes-drain-resume = {
              description = "Settle Kubernetes worker maintenance that a restart interrupted";
              wantedBy = ["multi-user.target"];
              requires = ["sysinit.target"];
              after = ["sysinit.target"] ++ map (worker: "${worker.kubeletUnit}.service") services;
              before = ["shutdown.target"];
              conflicts = ["shutdown.target"];
              restartIfChanged = false;
              unitConfig.DefaultDependencies = false;
              unitConfig.StartLimitIntervalSec = 0;
              serviceConfig =
                recovery
                // {
                  Type = "exec";
                  RemainAfterExit = true;
                  ExecStart = "${cli} resume";
                  Restart = "on-failure";
                  RestartSec = 10;
                  RestartPreventExitStatus = 2;
                };
            };
          }
          // lib.optionalAttrs (drained != []) {
            idr-kubernetes-drain-forgotten = {
              description = "End Kubernetes worker turns that nothing completes any more";
              serviceConfig =
                recovery
                // {
                  Type = "oneshot";
                  ExecStart = "${cli} forgotten";
                };
            };
            idr-kubernetes-drain-shutdown = {
              description = "Drain Kubernetes workers before the machine shuts down";
              wantedBy = ["multi-user.target"];
              wants = ["systemd-logind.service"];
              after = ["dbus.service" "systemd-logind.service"];
              serviceConfig =
                maintenance
                // {
                  Type = "exec";
                  ExecStart = "${cli} shutdown";
                  Restart = "always";
                  RestartSec = 5;
                };
            };
          }
          // lib.listToAttrs (map (worker: let
            # Kubelet sets up its shutdown manager only at startup. The
            # dependency also changes its unit when polkit is enabled live.
            policy = lib.optionals (config.security.polkit.enable && lib.elem worker.kubeletUnit delayedKubelets) ["polkit.service" "systemd-logind.service"];
          in
            lib.nameValuePair worker.kubeletUnit {
              wants = policy;
              after = policy;
              # The hold of a worker that drained at a shutdown runs last, so
              # that it learns whether the other conditions let kubelet start.
              serviceConfig.ExecCondition = lib.mkMerge [
                (lib.mkBefore ["+${cli} gate ${worker.name}"])
                (lib.mkAfter ["+${cli} hold ${worker.name}"])
              ];
              serviceConfig.ExecStartPost = ["+${cli} started ${worker.name}"];
            })
          services);
        # Keep the upstream entry point and its original flags for direct
        # switches, deploy-rs activations and deploy-rs rollback alike.
        system.activatableSystemBuilderCommands = lib.mkIf config.system.switch.enable (lib.mkAfter ''
          (
            source ${pkgs.buildPackages.makeWrapper}/nix-support/setup-hook
            mv "$out/bin/switch-to-configuration" "$out/bin/idr-switch"
            makeWrapper ${cli} "$out/bin/switch-to-configuration" \
              --add-flags "switch ''${!toplevelVar} $out/bin/idr-switch"
          )
        '');
      }
      (lib.optionalAttrs (options.environment ? persistence) {
        environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
          ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = [
            {
              directory = state;
              mode = "0700";
            }
          ];
        };
      })
    ]))
  ];
}
