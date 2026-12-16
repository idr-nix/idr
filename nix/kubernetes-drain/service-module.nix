top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ./worker-service.nix top) local maintenance;
  cfg = config.idr.kubernetes-drain;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  exe = lib.getExe (pkgs.callPackage ./. {});
  unit = config.systemd.unitName;
  # As with the initial admission, a pending answer must not look like a
  # failed unit to the switch that the worker waits for.
  certify = pkgs.writers.writeNu "certify-worker" ''
    def main [unit: string] {
      loop {
        let attempt = ^${pkgs.coreutils}/bin/timeout 180s /run/current-system/sw/bin/idr-kubernetes-drain certify $unit | complete
        # An unsupported capability is a valid answer, with its reason here.
        if $attempt.exit_code != 75 {
          print --stderr --no-newline $attempt.stderr
          exit $attempt.exit_code
        }
        sleep 5sec
      }
    }
  '';
  # Also without any capability, to withdraw earlier ones.
  certifies = cfg.rolling.enable;
  restages = cfg.rolling.enable && cfg.restageChecks != [];
  argv = types.addCheck (types.nonEmptyListOf (types.coercedTo types.path toString types.str)) (xs: lib.hasPrefix "/" (lib.head xs));
  arg = type: description: mkOption {inherit type description;};
  absolute = types.strMatching "/.*";
  name = types.addCheck types.nonEmptyStr (s: !(lib.hasSuffix ".service" s) && !(lib.hasInfix "/" s));
  check = description:
    mkOption {
      inherit description;
      type = argv;
      readOnly = true;
    };
  own = ''source="${unit}"'';
  kl = config.services.kubelet.idr.kubelet or {};
  configured = v: v != null && v != "";
  alerts = {
    IdrKubernetesWorkerBundlePending = {
      expr = "idr_kubernetes_worker_bundle_selected{${own}} == 0";
      for = "2h";
      annotations.summary = "Worker {{ $labels.source }} on {{ $labels.machine }} has not selected its configured kubelet bundle for 2 hours. `idr-kubernetes-drain status` on the machine names the last result.";
    };
    IdrKubernetesWorkerMaintenanceFailed = {
      # A queued change records each retry as waiting until it fails again.
      expr = ''max_over_time(idr_kubernetes_worker_maintenance_result{${own},result="failed"}[1h]) == 1 and ignoring(result) idr_kubernetes_worker_bundle_selected{${own}} == 0'';
      for = "5m";
      annotations.summary = "A maintenance of worker {{ $labels.source }} on {{ $labels.machine }} failed within the last hour, and its kubelet bundle is still pending. `idr-kubernetes-drain status` on the machine names the reason.";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.telemetry];
  # Without a controller, the worker's kubelet ends its Pods in time at a
  # shutdown, so that their controllers replace them at once. With one, the
  # worker drains first. Kubelet would end the Pods on the same signal from
  # logind, before the drain.
  options.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [
        # Fixed values: a default that read the other settings would recurse.
        # The NixOS module refuses combinations that kubelet does not accept.
        ({options, ...}: {
          config = lib.optionalAttrs (options ? idr.kubelet.settings) {
            idr.kubelet.settings = lib.mkIf (!cfg.rolling.enable) {
              shutdownGracePeriod = lib.mkDefault "60s";
              shutdownGracePeriodCriticalPods = lib.mkDefault "20s";
            };
          };
        })
      ];
    });
  };
  options.idr.kubernetes-drain = {
    identityFile = arg absolute "Root-owned v1 worker identity, which the node service publishes in each boot before the kubelet can start.";
    managementUnit = arg name "Full name of the mesh parent without .service.";
    kubeletUnit = arg name "Full kubelet unit name without .service.";
    runtimeUnit = arg name "Full container runtime unit name without .service.";
    cniUnit = arg name "Full CNI agent unit name without .service.";
    runtimeSocket = arg absolute "Private Unix socket of this worker's CRI.";
    runtimeFile = mkOption {
      type = types.nullOr absolute;
      default =
        if options.idr ? kubernetes-node
        then config.idr.kubernetes-node.runtimeFile
        else null;
      defaultText = lib.literalMD "The description that `kubernetes-node` publishes, if the worker uses it.";
      description = "Root-owned version 1 JSON description of the running worker with unit, node, isolation and init. Set it if kubelet can run in mount namespaces of the worker's own. Maintenance then waits while the file is missing.";
    };
    cniLifetime = arg (types.strMatching ".+[.]service") "Guarded CNI lifetime unit with .service.";
    readyCheck = arg argv "Host command verifying local worker readiness including the CNI and Service access.";
    controller = {
      host = arg (types.strMatching "[a-zA-Z0-9.-]+") "Drain controller DNS and TLS name on the management network.";
      caFile = arg types.path "PEM trust roots for the drain controller.";
      port = arg types.port "Drain controller TLS port.";
    };
    enrollment = {
      signDrain = arg argv "Sign a drain challenge from standard input with the individual enrollment key.";
      bindingFile = arg absolute "Durable registration binding including the authorized Node UID.";
    };
    capabilities = mkOption {
      type = types.attrsOf argv;
      default = {};
      description = "Commands that test the live worker for a capability, by name. They run as root and print the label value (`v1` for `user-namespaces`). Exit status 1 means unsupported, 75 not yet known.";
    };
    releaseChecks = mkOption {
      type = types.listOf argv;
      default = [];
      description = "Commands that confirm, after all Pods have left, that host services hold nothing for this worker any more. They run as root. Exit status 0 means released. The drain repeats others until its deadline.";
    };
    restageChecks = mkOption {
      type = types.listOf argv;
      default = [];
      description = "Commands that print the names of the PersistentVolumes that this worker has to stage again, as after a replaced key, one per line. They run as root. Exit status 0 means that the list is complete, 75 that it is not known yet. The worker regularly moves the Pods that use them in its cluster's turn, and waits until they are no longer listed.";
    };
    rolling = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Automatically coordinate disruptive switches. Without an authority they stay blocked.";
      };
      wait = mkOption {
        type = types.nullOr types.ints.unsigned;
        default = 30;
        description = "Seconds to wait for a turn for a budget-only change before queuing it. Zero queues immediately. Null waits up to timeoutSeconds and fails if no turn is available. Once the drain starts the switch waits for the worker to return. A newer minor version of Kubernetes is always queued.";
      };
      timeoutSeconds = mkOption {
        type = types.ints.positive;
        default = import ./timeout.nix;
        description = "Deadline in seconds for acquiring a turn, draining, and for readiness after activation.";
      };
      shutdownWaitSeconds = mkOption {
        type = types.ints.unsigned;
        default = cfg.rolling.timeoutSeconds;
        defaultText = lib.literalExpression "config.idr.kubernetes-drain.rolling.timeoutSeconds";
        description = "How long a shutdown of the machine waits for the cluster's turn. If the controller cannot say who holds the turn for a minute, the worker stops without a drain.";
      };
      bundle = mkOption {
        type = types.nullOr types.package;
        default = null;
        description = "Immutable tree consumed by kubelet via current. Change its contents to stage an isolated rollout.";
      };
      kubelet = mkOption {
        type = types.nullOr types.raw;
        default = null;
        internal = true;
        description = "The kubelet's program, which maintenance then selects together with the bundle, as kubelet.json. Set by kubernetes-node.";
      };
      selection = mkOption {
        type = types.nullOr types.package;
        readOnly = true;
        internal = true;
        description = "What current leads to once the worker has selected this configuration: the bundle and the kubelet's program.";
      };
    };
    versionCheck = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          unit = mkOption {
            type = types.str;
            description = "Unit that compares the versions, until the selected kubelet is the configured one.";
          };
          passed = mkOption {
            type = absolute;
            description = "File with the newest minor version of Kubernetes that the API servers allow the kubelet to run. A start that it does not allow leaves the file holds beside it.";
          };
        };
      });
      default = null;
      internal = true;
      description = "What tells whether the API servers allow a version of kubelet. Set by kubernetes-node.";
    };
    staticPods = mkOption {
      type = types.bool;
      readOnly = true;
      internal = true;
      description = "Whether the kubelet runs static Pods, which a drain cannot move.";
    };
    current = mkOption {
      type = types.str;
      readOnly = true;
      description = "Stable symlink to the selected, garbage-collection rooted worker bundle.";
    };
    closedCheck = check "Read-only command to verify closed producer admission for the runtime.";
    runtimeDrainedCheck = check "Read-only admission and runtime checks for the CNI guard.";
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.managementUnit == unit;
          message = "Import kubernetes-drain on the worker's management parent ${unit}.";
        }
      ];
      idr.kubernetes-drain = {
        current = "/nix/var/nix/gcroots/idr-kubernetes-drain/${unit}";
        rolling.selection =
          if cfg.rolling.kubelet == null
          then cfg.rolling.bundle
          else
            pkgs.runCommandLocal "kubernetes-worker-bundle" {
              program = builtins.toJSON cfg.rolling.kubelet;
              passAsFile = ["program"];
            } ''
              mkdir "$out"
              ${lib.optionalString (cfg.rolling.bundle != null) ''
                cp -a ${cfg.rolling.bundle}/. "$out/"
                chmod u+w "$out"
                if [ -e "$out/kubelet.json" ]; then
                  echo "rolling.bundle must not contain kubelet.json" >&2
                  exit 1
                fi
              ''}
              cp "$programPath" "$out/kubelet.json"
            '';
        staticPods = lib.any configured [
          (kl.settings.staticPodPath or null)
          (kl.settings.staticPodURL or null)
          (kl.flags.pod-manifest-path or null)
          (kl.flags.manifest-url or null)
        ];
        closedCheck = [exe "closed" unit];
        runtimeDrainedCheck = [exe "drained" unit (lib.getExe (pkgs.callPackage ../systemd/mounts {}))];
      };
      # Equal for the workers of one machine, without revealing its ID.
      idr.kubernetes-drain.capabilities.host = lib.mkDefault ["${systemdPackage}/bin/systemd-id128" "machine-id" "--app-specific=6c1f2a7e9b0d4c3f8e5a1b2c3d4e5f60"];
      idr.telemetry.metrics.maintenance = {
        format = "prometheus";
        file = "/var/lib/idr-kubernetes-drain/${unit}.prom";
      };
      idr.telemetry.alerts.idr-kubernetes-worker.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
      systemd.services.drain-rpc = {
        description = "Authenticate one worker maintenance request for ${unit}";
        unitConfig.StartLimitIntervalSec = 0;
        restartIfChanged = false;
        serviceConfig =
          import ../kubernetes-node/root-helper.nix top
          // {
            Type = "oneshot";
            Restart = "no";
            ExecStart = "${exe} rpc ${unit}";
            TimeoutStartSec = 140;
            ReadWritePaths = ["/var/lib/idr-kubernetes-drain"];
          };
      };
    }
    # A restarted kubelet or runtime can have gained or lost a capability.
    (lib.mkIf certifies {
      systemd.services.certify = {
        description = "Prove the capabilities of worker ${unit}";
        wantedBy = ["${cfg.kubeletUnit}.service"];
        after = ["${cfg.kubeletUnit}.service"];
        partOf = ["${cfg.kubeletUnit}.service"];
        unitConfig.StartLimitIntervalSec = 0;
        restartTriggers = [(builtins.toJSON cfg.capabilities)];
        serviceConfig =
          local
          // {
            Type = "exec";
            RemainAfterExit = true;
            CapabilityBoundingSet = lib.mkDefault ["CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE"];
            ExecStart = "${certify} ${unit}";
            Restart = "on-failure";
            RestartSec = "10s";
          };
      };
    })
    # Started by a switch, it would wait for the host lock that the
    # activation holds.
    (lib.mkIf restages {
      systemd.services.restage = {
        description = "Move the Pods of volumes that worker ${unit} has to stage again";
        restartIfChanged = false;
        serviceConfig =
          maintenance
          // {
            Type = "oneshot";
            ExecStart = "/run/current-system/sw/bin/idr-kubernetes-drain restage ${unit}";
          };
      };
      systemd.timers.restage = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnActiveSec = "5min";
          OnUnitInactiveSec = "15min";
          RandomizedDelaySec = "5min";
        };
      };
    })
    (lib.optionalAttrs (options ? idr.network) {idr.network.units = ["drain-rpc"] ++ lib.optional certifies "certify";})
    (lib.optionalAttrs (options ? idr.preset.units) {
      idr.preset.units = {
        drain-rpc.enable = false;
        certify = lib.mkIf certifies {enable = false;};
        restage = lib.mkIf restages {enable = false;};
      };
    })
  ];
}
