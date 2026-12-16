top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.kubernetes-state;
  secrets = lib.attrValues cfg.credentials;
  systemctl = lib.getExe' systemdPackage "systemctl";
  unit = config.systemd.unitName;
  # During a synchronous worker turn, drain restarts these publishers
  # after the local workers can accept Pods again.
  hold = "/run/idr-kubernetes-drain/hold-publishers";
  # A static linked unit need not report enabled. A disabled NixOS
  # service is absent or masked with a link to /dev/null.
  installed = "/etc/systemd/system/${unit}.service";
  available = lib.optional cfg.wait "!${hold}";
  # An early deployment can leave the NixOS lock file before multi-user
  # without running this unit's switch job.
  switched = "/run/nixos/${unit}-switch.started";
  recover = pkgs.writers.writeNu "kubernetes-state-recover" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [systemdPackage pkgs.util-linux])];
  } (builtins.readFile ./recover.nu);
  own = ''source="${unit}"'';
  ended = "idr_kubernetes_state_run_end_timestamp_seconds{${own}}";
  alerts = {
    # The main unit and the pass report separately. The run that ended
    # last counts, whichever of them ran it.
    IdrKubernetesStateFailed = {
      expr = "max without (trigger) (${ended} and idr_kubernetes_state_run_failed{${own}} == 1) >= max without (trigger) (${ended})";
      for = "15m";
      annotations.summary = "The last run of the Kubernetes publisher {{ $labels.source }} on {{ $labels.machine }} failed or waits for bootstrap or for images on the workers, and none has succeeded since. Its journal has the reason.";
    };
    # A run that waits for bootstrap may have spent its timeout on an
    # admission policy that bootstrap has yet to install. The alert above
    # reports a wait that lasts.
    IdrKubernetesStateSlow = {
      expr = ''idr_kubernetes_state_run_phase_seconds{${own},phase=~"lock|checks|apply|rollback"} > ${toString cfg.timeout} / 2 unless ignoring (phase, outcome) idr_kubernetes_state_run_outcome{${own},outcome="waiting"} == 1'';
      annotations.summary = "The phase {{ $labels.phase }} of the last run of {{ $labels.source }} on {{ $labels.machine }} for the trigger {{ $labels.trigger }} took {{ $value | humanizeDuration }}, more than half of its timeout.";
    };
    IdrKubernetesStateCostly = {
      expr = "idr_kubernetes_state_run_cpu_seconds{${own}} > 10";
      annotations.summary = "The last run of {{ $labels.source }} on {{ $labels.machine }} for the trigger {{ $labels.trigger }} used {{ $value | humanizeDuration }} of CPU time. Check its API request counts and how many objects changed.";
    };
  };
  # What the last run of the main unit and of the pass did, in the state
  # directory of a dynamic user, through its link.
  reports = {
    service = "/var/lib/${unit}/metrics.prom";
    pass = "/var/lib/${unit}/pass.prom";
  };
  # Repeats the run in the background if it waits for bootstrap or images.
  repeat = report: "-+${recover} after ${report} ${unit}-recover.service";
  access = {
    DynamicUser = true;
    # All units share the state directory and its lock.
    User = "idr-state-${builtins.substring 0 12 (builtins.hashString "sha256" unit)}";
    StateDirectory = unit;
    StateDirectoryMode = "0700";
    # A oneshot's LoadCredential files are inaccessible to ExecReload.
    SupplementaryGroups = lib.unique (map (s: s.group) secrets);
  };
  # The wait for another run, the checks, the application and the rollback
  deadline =
    (
      if cfg.wait
      then 4
      else 2
    )
    * cfg.timeout
    + 30;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [preset telemetry (top.idr-lib.kubernetes.needs [cfg.api.server] ["switch"])];
  options.idr.kubernetes-state = lib.mkOption {
    type = lib.types.submodule (import ./declaration.nix {
      inherit (top) idr-lib;
      inherit pkgs;
    });
    description = "One cluster declaration applied by the designated host.";
  };
  config = {
    idr.stateDirectories.default = "/var/lib/private/${unit}";
    idr.secrets-used = secrets;
    # Each run reads its client certificate, and the previous values that
    # only a rollback needs.
    idr.secrets-restarts = lib.unique (lib.concatLists (lib.mapAttrsToList (name: s: lib.optional (!(lib.hasPrefix "previous" name || lib.elem name ["cert" "certKey"])) s.restartTarget) cfg.credentials));
    idr.telemetry.metrics.runs = {
      format = "prometheus";
      file = reports.service;
    };
    idr.telemetry.metrics.pass = {
      format = "prometheus";
      file = reports.pass;
    };
    idr.telemetry.alerts.idr-kubernetes-state.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    systemd.service = {
      description = "Apply Kubernetes state of ${cfg.name}";
      # Network commit waits for mesh workloads. Queue the initial apply
      # outside the boot transaction so the API can come up independently.
      wantedBy = lib.mkOverride 900 [];
      # Mesh defaults to a restart job. The publisher must start alongside
      # new local API endpoints, after the switch's restart transaction.
      stopIfChanged = true;
      onFailure = ["${unit}-recover.service"];
      unitConfig.ConditionPathExists = available;
      serviceConfig = {
        Type = "oneshot";
        Restart = "no";
        RemainAfterExit = true;
        inherit (access) DynamicUser User StateDirectory StateDirectoryMode SupplementaryGroups;
        ExecStart = "${lib.getExe cfg.command} --service";
        # Bootstrap's part of the declaration is missing, so far.
        SuccessExitStatus = 77;
        ExecStartPost = repeat reports.service;
        # Unit conditions are not evaluated on reload.
        ExecReload = lib.optional cfg.wait "+${pkgs.coreutils}/bin/test ! -e ${hold}" ++ ["${lib.getExe cfg.command} --reload"];
        TimeoutStartSec = deadline;
      };
    };
    # Announce a deployment, but not a boot, once the state is applied.
    systemd.services.retry = {
      enable = lib.any (n: n.retryToken) (lib.attrValues cfg.namespaces);
      description = "Announce a deployment of ${cfg.name}";
      # Not wanted by the publisher, which also restarts for a changed secret.
      # After a worker turn on this host, the drain starts this unit. It does
      # not require the publisher either: at a boot that would start the
      # publisher with the machine, which must not wait for the API.
      wantedBy = ["multi-user.target"];
      after = ["${unit}.service" "${unit}-switch.service"];
      unitConfig.ConditionFileNotEmpty = installed;
      unitConfig.ConditionPathExists = available;
      serviceConfig =
        access
        // {
          Type = "oneshot";
          Restart = "no";
          ExecCondition = [
            "${systemctl} is-active --quiet sysinit-reactivation.target"
            "${systemctl} is-active --quiet ${unit}.service"
          ];
          ExecStart = "${lib.getExe cfg.command} --retry";
          # It does not fail a deployment that comes before bootstrap or
          # while the API is down. The next deployment announces again.
          SuccessExitStatus = [75 77];
          TimeoutStartSec = cfg.timeout + 30;
        };
    };
    # Only a declared Pod needs somebody to create its successor. Files can
    # declare one too, in which case the program decides.
    systemd.services.pods = {
      enable = lib.any (n: n.files != [] || lib.any (r: (r.kind or null) == "Pod") n.resources) (lib.attrValues cfg.namespaces);
      description = "Recreate replaced standalone Pods of ${cfg.name}";
      wantedBy = ["multi-user.target"];
      after = ["${unit}.service"];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig =
        access
        // {
          Type = "exec";
          ExecStart = "${lib.getExe cfg.command} --pods";
          Restart = "on-failure";
          RestartSec = 15;
        };
    };
    # Every deployment repairs what changed behind the publisher's back and,
    # after a rollback, what the failed declaration left. It does not wait
    # for readiness, and it runs in the background: the API may be down, and
    # this deployment may be the one that brings it back.
    systemd.services.pass = {
      description = "Apply Kubernetes state of ${cfg.name} again after a deployment";
      # A restart of the main unit, as for a changed secret, comes first.
      partOf = ["${unit}.service"];
      after = ["${unit}.service"];
      onFailure = ["${unit}-recover.service"];
      serviceConfig =
        access
        // {
          Type = "oneshot";
          Restart = "no";
          ExecStart = "${lib.getExe cfg.command} --pass";
          SuccessExitStatus = 77;
          ExecStartPost = repeat reports.pass;
          # It first waits for a run that began before.
          TimeoutStartSec = 2 * cfg.timeout + 30;
        };
    };
    idr.network.units = ["retry" "pods" "pass"];
    systemd.services.boot = {
      description = "Start ${unit} after boot";
      wantedBy = ["multi-user.target"];
      after = ["multi-user.target"];
      unitConfig = {
        DefaultDependencies = false;
        ConditionFileNotEmpty = installed;
        ConditionPathExists = ["!${switched}"] ++ available;
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "+${systemctl} start --no-block -- ${unit}.service";
      };
    };
    # The API, or what the publisher requires, such as the cluster's
    # bootstrap or the images of a rollout, can be ready long after a run
    # gave up.
    systemd.services.recover = {
      description = "Repeat runs of ${unit} that wait for the API, bootstrap or images";
      # It waits while a switch runs, so a switch must not wait for it.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "+${recover} ${unit}.service ${reports.service} ${unit}-pass.service ${reports.pass}";
        TimeoutStartSec = "infinity";
      };
    };
    # NixOS waits for restarts and active targets, but does not track a
    # newly enabled oneshot. Join its start job during the normal service
    # transaction, after reactivation, so local dependencies can start too.
    # The repair of the previous deployment gives way to this one.
    systemd.services.switch = {
      description = "Wait for ${unit} on deployment";
      unitConfig.ConditionFileNotEmpty = installed;
      unitConfig.ConditionPathExists = available;
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecCondition = "${systemctl} is-active --quiet sysinit-reactivation.target";
        ExecStartPre = "+${pkgs.coreutils}/bin/touch ${switched}";
        ExecStart = [
          # Its pause may have grown to 15 minutes since an earlier deployment.
          "+${systemctl} try-restart --no-block -- ${unit}-recover.service"
          "+${systemctl} stop -- ${unit}-pass.service"
          "+${systemctl} start -- ${unit}.service"
          "+${systemctl} start --no-block -- ${unit}-pass.service"
        ];
        TimeoutStartSec = deadline + 10;
      };
    };
  };
}
