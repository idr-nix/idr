top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  k = top.idr-lib.kubernetes;
  cfg = config.idr.kubernetes-pod-mesh;
  inherit (cfg) api;
  packages = top.inputs.nixpkgs.legacyPackages;
  pkgs = packages.${systemdPackage.stdenv.hostPlatform.system};
  option = options.idr.kubernetes-pod-mesh.declaration;
  declarationWith = pkgs:
    types.submodule [
      (import ./declaration.nix {
        inherit (top) idr-lib;
        inherit pkgs;
        evaluateFor = system: (declarationWith packages.${system}).merge option.loc option.definitionsWithLocations;
      })
      {
        options.ipv6Prefix = mkOption {
          default = config.idr.mesh.ipv6Prefix;
          defaultText = lib.literalMD "the controller's `idr.mesh.ipv6Prefix`";
        };
      }
    ];
  program = lib.getExe (pkgs.callPackage ./controller {});
  unit = config.systemd.unitName;
  secrets = k.apiSecrets api;
  systemctl = lib.getExe' systemdPackage "systemctl";
  installed = "/etc/systemd/system/${unit}.service";
  readyFile = "/run/${unit}/ready";
  metricsFile = "/run/${unit}/metrics.prom";
  # Deploying another declaration leaves a running controller alone: it reads
  # the declaration from the cluster.
  settings = declaration:
    pkgs.writeText "pod-mesh.json" (builtins.toJSON {
      api = {
        server = lib.removeSuffix "/" api.server;
        inherit (api) tlsServerName;
        caFile = "${api.caFile}";
        certFile = api.client.cert.path;
        keyFile = api.client.certKey.path;
      };
      inherit readyFile metricsFile declaration;
      # Only the deployment job reads the timeout. Changing it must not
      # restart the replica and hand its lease to another machine.
      timeout =
        if declaration.id == ""
        then 0
        else cfg.timeout;
    });
  groups = lib.unique (map (s: s.group) secrets);
  # A deployment is under way, not a boot.
  switching = "${systemctl} is-active --quiet sysinit-reactivation.target";
  alerts = {
    IdrPodMeshBindingDenied = {
      expr = "idr_pod_mesh_binding_approved == 0";
      for = "10m";
      annotations.summary = "The mesh binding {{ $labels.binding }} is not approved, so its Pods cannot start. The reason is in its Approved condition.";
    };
    IdrPodMeshBindingUnsettled = {
      expr = "idr_pod_mesh_binding_unsettled_seconds > 1800";
      annotations.summary = "A change of the mesh binding {{ $labels.binding }} has been unfinished for half an hour: {{ $labels.reason }}. The Pod is in its Settled condition.";
    };
    IdrPodMeshControllerFailing = {
      expr = "rate(idr_pod_mesh_controller_failures_total[10m]) > 0.05";
      for = "10m";
      annotations.summary = "The Pod mesh controller on {{ $labels.machine }} keeps failing to apply its decisions. New and changed bindings wait.";
    };
    IdrPodMeshControllerBusy = {
      expr = "rate(idr_pod_mesh_controller_seconds_total[10m]) > 0.8 or rate(idr_pod_mesh_controller_cpu_seconds_total[10m]) > 0.5";
      for = "10m";
      annotations.summary = "The Pod mesh controller on {{ $labels.machine }} spends over 80% of its time on decisions and API calls or uses over half a CPU core.";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.mesh top.self.modules.service.telemetry];
  options.idr.kubernetes-pod-mesh = {
    api = mkOption {
      type = types.addCheck k.types.api (a: a.client != null);
      description = "Kubernetes HTTPS API with the controller's client certificate, issued to the declaration's `controllerUser`.";
    };
    declaration = mkOption {
      type = declarationWith pkgs;
      description = "The cluster's Pods on the mesh. The workers, the gateways, bootstrap and the drain controller take their parts from it. A deployment checks it and waits on the active replica. The controller itself reads what bootstrap installed.";
    };
    timeout = mkOption {
      type = types.ints.positive;
      default = 180;
      description = "Time limit in seconds for checking the declaration at deployment. Only the active replica waits for bootstrap, approval and changes to the Pods. What remains then continues in the background, and the deployment succeeds. The binding's status and alerts report a later failure. The machine's deploy-rs activation timeout grows with it.";
    };
  };
  config = {
    assertions = [
      {
        assertion = config.idr.mesh.enable && !config.idr.mesh.singleton.enable;
        message = "The Pod mesh controller needs a mesh ID of its own. Its replicas share a mesh lease and keep their own addresses, so omit singleton.";
      }
      {
        assertion = builtins.match "https://[^/]+/?" api.server != null;
        message = "The Pod mesh controller needs the API as https://host:port.";
      }
    ];
    idr.mesh.leases = ["controller"];
    idr.mesh.dependencies = k.meshPeers [api.server];
    idr.mesh.dependents = ["deployment" "switch"];
    # A replica that cannot reach the API gives the lease to one that can.
    idr.mesh.healthChecks.kubernetes-api = {
      exec = [program "ready" readyFile];
      intervalSeconds = 10;
      successThreshold = 1;
    };
    idr.network.units = ["deployment"];
    idr.secrets-used = secrets;
    idr.telemetry.metrics.pod-mesh = {
      format = "prometheus";
      file = metricsFile;
    };
    idr.telemetry.alerts."idr-${unit}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    process.argv = [
      program
      "run"
      (toString (settings {
        id = "";
        templates = [];
        bindings = [];
      }))
    ];
    systemd.service = {
      description = "Approve the mesh bindings of Kubernetes Pods";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = unit;
        SupplementaryGroups = groups;
        # Another replica got the lease, or the API went away.
        RestartSec = "2s";
      };
    };
    # Only a deployment starts it: each run retries the rotations that failed.
    systemd.services.deployment = {
      description = "Wait for the mesh bindings of this deployment";
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        Restart = "no";
        DynamicUser = true;
        SupplementaryGroups = groups;
        # Joining idr.mesh.units would also start this job on a restart.
        BindReadOnlyPaths = ["-${config.idr.mesh.sharedDirectory}/leases:/run/idr-mesh/leases"];
        ExecStart = "${program} deployment ${settings cfg.declaration.expected}";
        TimeoutStartSec = cfg.timeout + 60;
      };
    };
    # NixOS does not start an inactive oneshot again for an unchanged
    # deployment, unless a target wants it.
    systemd.services.switch = {
      description = "Wait for ${unit} on deployment";
      wantedBy = ["multi-user.target"];
      unitConfig.ConditionFileNotEmpty = installed;
      serviceConfig = {
        Type = "oneshot";
        ExecCondition = switching;
        ExecStart = "+${systemctl} start -- ${unit}-deployment.service";
        TimeoutStartSec = cfg.timeout + 90;
      };
    };
  };
}
