top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  k = top.idr-lib.kubernetes;
  cfg = config.idr.kubernetes-drain-controller;
  inherit (cfg) api serving;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  exe = lib.getExe (pkgs.callPackage ./. {});
  secrets = k.apiSecrets api ++ k.leafSecrets serving;
  endpoint = builtins.match "https://([a-zA-Z0-9.-]+|[[][0-9a-fA-F:]+[]])(:([0-9]+))?(/.*)?" api.server;
  port =
    if builtins.elemAt endpoint 2 == null
    then "443"
    else builtins.elemAt endpoint 2;
  host = lib.removePrefix "[" (lib.removeSuffix "]" (builtins.head endpoint));
  tls = api.tlsServerName;
  admission = import ./admission.nix {
    inherit lib;
    inherit (cfg) username;
    namespaces = lib.unique cfg.kubevirtNamespaces;
  };
  unit = config.systemd.unitName;
  own = ''source="${unit}"'';
  alerts = {
    IdrKubernetesRolloutProblem = {
      expr = "idr_kubernetes_rollout_problem{${own}} == 1";
      for = "15m";
      annotations.summary = "The drain controller {{ $labels.source }} on {{ $labels.machine }} cannot continue Pod replacements. Its journal has the reason.";
    };
    IdrKubernetesIsolationUnverified = {
      expr = "idr_kubernetes_isolation_verified{${own}} == 0";
      for = "15m";
      annotations.summary = "Not every Kubernetes API server is known to apply the current Pod isolation policy.";
    };
    IdrKubernetesReplacementFailed = {
      expr = ''idr_kubernetes_isolation_pods{${own},state="failed"} > 0'';
      for = "10m";
      annotations.summary = "{{ $value }} Pods that were replaced for their isolation have no Ready successor.";
    };
    IdrKubernetesExceptionRevocationBlocked = {
      expr = ''idr_kubernetes_isolation_pods{${own},state="withdrawn"} > 0'';
      for = "30m";
      annotations.summary = "{{ $value }} Pods still share their worker's user namespace after their exception was withdrawn.";
    };
    IdrKubernetesIsolationPreparing = {
      expr = ''idr_kubernetes_isolation_phase{${own},phase="preparing"} == 1'';
      for = "1d";
      annotations.summary = "Pod isolation has waited a day for workers that support it. The ConfigMap kube-system/idr-pod-isolation-status names the reason.";
    };
    IdrKubernetesIsolationBlocked = {
      expr = ''idr_kubernetes_isolation_pods{${own},state="outstanding"} > 0'';
      for = "1d";
      annotations.summary = "{{ $value }} Pods have waited for a day to run isolated. The ConfigMap kube-system/idr-pod-isolation-status names the reasons.";
    };
    IdrKubernetesReplacementLong = {
      expr = "idr_kubernetes_pod_replacement_active{${own}} == 1";
      for = "30m";
      annotations.summary = "One Pod replacement has kept other Kubernetes maintenance waiting for half an hour.";
    };
    IdrKubernetesRolloutCostly = {
      expr = "rate(idr_kubernetes_rollout_sweep_seconds_total{${own}}[1h]) > 0.3";
      for = "1h";
      annotations.summary = "Scanning the cluster for Pod replacements takes a third of the drain controller's time.";
    };
    IdrKubernetesDrainTurnLong = {
      expr = "idr_kubernetes_drain_turn_held{${own}} == 1";
      for = "30m";
      annotations.summary = "Worker {{ $labels.worker }} has held the maintenance turn for half an hour. Other drains and Pod replacements wait meanwhile.";
    };
    IdrKubernetesDrainCPU = {
      expr = "rate(idr_kubernetes_drain_cpu_seconds_total{${own}}[10m]) > 0.5";
      for = "10m";
      annotations.summary = "Drain controller {{ $labels.source }} on {{ $labels.machine }} uses over half a CPU core. Check the counts of worker requests, registration reads and API calls.";
    };
    IdrKubernetesDrainWorkerAway = {
      expr = "time() - idr_kubernetes_drain_parked_since_timestamp_seconds{${own}} > 86400";
      annotations.summary = "Worker {{ $labels.worker }} has been away for a day since a drain at its shutdown. Its Node stays cordoned until it returns, which it does by itself once its kubelet may start; IdrKubernetesWorkerVersionHeld fires if the version check holds it. Retire it only if its machine does not come back.";
    };
    IdrKubernetesDrainFailed = {
      expr = ''increase(idr_kubernetes_drain_turns_total{${own},result=~"refused|cancelled"}[1h]) > 0'';
      annotations.summary = "The drain controller {{ $labels.source }} on {{ $labels.machine }} refused or cancelled a worker drain within the last hour. The worker's deployment or `idr-kubernetes-drain status` names the reason.";
    };
    IdrKubernetesRolloutStale = {
      expr = "time() - idr_kubernetes_rollout_status_timestamp_seconds{${own}} > 900";
      for = "5m";
      annotations.summary = "The drain controller {{ $labels.source }} on {{ $labels.machine }} has not reported for 15 minutes.";
    };
  };
  infra = cfg.managedInfrastructure;
  csi = lib.any (p: p.kind == "csi") (lib.attrValues infra);
  settings = pkgs.writeText "drain-controller.json" (builtins.toJSON {
    inherit (cfg) maxConcurrentTurns port bindingCommand managedInfrastructure kubevirtNamespaces storageClasses capabilities ephemeralDrivers apiServers;
    apiHost = host;
    apiPort = lib.toInt port;
    # The name that each API server's certificate has to have.
    apiName =
      if tls == null
      then host
      else tls;
    managedDaemonSets = lib.mapAttrs (_: _: {}) infra // lib.mapAttrs (_: d: d.hostPaths) cfg.managedDaemonSets;
    inherit (admission) probe;
    metrics = "/run/${unit}/metrics.prom";
    cert = serving.cert.path;
    key = serving.certKey.path;
    endpoint = {
      server = "https://${builtins.head endpoint}:${port}";
      tlsServerName = tls;
      caFile = "${api.caFile}";
      certFile = api.client.cert.path;
      keyFile = api.client.certKey.path;
    };
    prefix = lib.removeSuffix "/" (lib.optionalString (builtins.elemAt endpoint 3 != null) (builtins.elemAt endpoint 3));
  });
  rule = group: resources: verbs: {
    inherit resources verbs;
    apiGroups = [group];
  };
  name = "idr-worker-drain";
  grant = grantNamed name;
  grantNamed = name: namespace: rules: let
    apiGroup = "rbac.authorization.k8s.io";
    base = {
      apiVersion = "${apiGroup}/v1";
      metadata = {inherit name;} // lib.optionalAttrs (namespace != "") {inherit namespace;};
    };
    kind =
      if namespace == ""
      then "ClusterRole"
      else "Role";
  in [
    (base // {inherit kind rules;})
    (base
      // {
        kind = "${kind}Binding";
        roleRef = {inherit apiGroup name kind;};
        subjects = [
          {
            inherit apiGroup;
            kind = "User";
            name = cfg.username;
          }
        ];
      })
  ];
in {
  _class = "service";
  key = toString ./controller.nix;
  imports = with top.self.modules.service; [preset telemetry (k.needs [api.server] [])];
  options.idr.kubernetes-drain-controller = {
    api = mkOption {
      type = k.types.api;
      description = "Kubernetes HTTPS API with this controller's client certificate.";
    };
    username = mkOption {
      type = types.nonEmptyStr;
      description = "API username of the drain controller for its role bindings.";
    };
    serving = mkOption {
      type = k.types.leaf;
      description = "TLS serving certificate and private key for worker requests.";
    };
    maxConcurrentTurns = mkOption {
      type = types.ints.positive;
      default = 1;
      description = "Maximum simultaneous maintenance turns per cluster. Above one, a new drain can start after previous workers have stopped and their applications are accounted for on other hosts.";
    };
    storageClasses = mkOption {
      type = types.attrsOf types.nonEmptyStr;
      default = {};
      description = "StorageClass names mapped to administrator-approved portable CSI drivers for verified Pod relocation.";
    };
    capabilities = mkOption {
      type = types.listOf (types.strMatching "[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?");
      apply = lib.unique;
      description = "Capabilities that enrolled workers can prove. Each becomes a Node label protected by NodeRestriction. The controller accepts proofs of worker isolation, raw RBD support and the worker's machine by default.";
    };
    ephemeralDrivers = mkOption {
      type = types.attrsOf types.nonEmptyStr;
      default = {};
      description = "CSI drivers of inline volumes whose contents the worker provides anew for each Pod. The value names the Pod label and annotation that prove the volume's origin. Admission has to protect both.";
    };
    apiServers = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Addresses of the individual API servers for verifying admission on each. By default all addresses of the API host name. Needed behind a load balancer.";
    };
    managedInfrastructure = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          kind = mkOption {
            type = types.enum ["csi" "virt-handler"];
            description = "Maintenance profile of this trusted node service.";
          };
          serviceAccount = mkOption {
            type = types.nonEmptyStr;
            description = "Dedicated ServiceAccount of the trusted DaemonSet.";
          };
          hostPaths = mkOption {
            type = types.attrsOf (types.strMatching "/.+");
            description = "Exact volume names and host paths of the authorized provider.";
          };
          driver = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Registered CSI driver supplied by the node plugin.";
          };
          deviceResources = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            description = "Generic KubeVirt device resources and possible PCI resources. Each worker must regain its own positive counts.";
          };
        };
      });
      default = {};
      description = "Explicitly trusted infrastructure DaemonSets keyed by namespace/name. Both template and Pod must opt in.";
    };
    kubevirtNamespaces = mkOption {
      type = types.listOf (types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?");
      default = [];
      description = "Namespaces whose VMs leave a worker in a drain as their `evictionStrategy` says: by a live migration, during which they are locked, or by a restart on another worker.";
    };
    migrationAdmission = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      description = "Public migration lock admission policy and binding for privileged installation.";
    };
    infrastructure = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      description = "Ordered bootstrap waves for migration admission, empty when migration is disabled.";
    };
    isolation = mkOption {
      type = types.attrs;
      readOnly = true;
      description = "Value for `idr.kubernetes-bootstrap.isolation`, which lets this controller roll out Pod isolation and move standalone Pods of state declarations.";
    };
    managedDaemonSets = mkOption {
      type =
        types.coercedTo (types.listOf (types.strMatching "[a-z0-9.-]+/[a-z0-9.-]+")) (names: lib.genAttrs names (_: {}))
        (types.attrsOf (types.submodule {
          options.hostPaths = mkOption {
            type = types.attrsOf (types.strMatching "/.+");
            default = {};
            description = "Exact volume names and host paths of the DaemonSet's `hostPath` volumes. A drain leaves their contents on the worker.";
          };
        }));
      default = {};
      description = "DaemonSets by namespace/name whose template and Pods may opt into withdrawal after application evacuation. A list names DaemonSets without host paths.";
    };
    bindingCommand = mkOption {
      type = types.addCheck (types.nonEmptyListOf (types.coercedTo types.path toString types.str)) (xs: lib.hasPrefix "/" (lib.head xs));
      description = "Read the trusted worker binding as JSON for the appended Node name. Fail on absent or retired registrations.";
    };
    port = mkOption {
      type = types.port;
      description = "TLS listener port on the management network.";
    };
    resources = mkOption {
      type = types.listOf types.attrs;
      readOnly = true;
      description = "Cluster bootstrap objects for maintenance, including the durable lock and restricted RBAC grants.";
    };
  };
  config = {
    assertions =
      lib.mapAttrsToList (ds: p: {
        assertion =
          builtins.match "[a-z0-9.-]+/[a-z0-9.-]+" ds
          != null
          && p.hostPaths != {}
          && (
            if p.kind == "csi"
            then p.driver != null && p.deviceResources == []
            else p.driver == null && builtins.all (d: builtins.elem "devices.kubevirt.io/${d}" p.deviceResources) ["kvm" "tun" "vhost-net"]
          );
        message = "Worker drain needs namespace/name, exact host paths and either a CSI driver or virt-handler device resources for ${ds}.";
      })
      infra
      ++ [
        {
          assertion = api.client != null;
          message = "The drain controller needs a client certificate in idr.kubernetes-drain-controller.api.client.";
        }
        {
          assertion = endpoint != null && (tls == null || builtins.match "[a-zA-Z0-9.-]+" tls != null);
          message = "Use a valid Kubernetes HTTPS endpoint and DNS TLS name for worker drains.";
        }
        {
          assertion = lib.all (ds: builtins.match "[a-z0-9.-]+/[a-z0-9.-]+" ds != null) (lib.attrNames cfg.managedDaemonSets);
          message = "Name each of managedDaemonSets as namespace/name.";
        }
      ];
    idr.kubernetes-drain-controller.capabilities = lib.mkBefore ((import ./worker-capabilities.nix) ++ ["raw-rbd" "host"]);
    idr.kubernetes-drain-controller.isolation = {
      controller = cfg.username;
      # Node plugins in managedInfrastructure are never part of the rollout.
      daemonSets = lib.attrNames cfg.managedDaemonSets;
      # A drain asks the publishers of standalone Pods for their successors.
      requesters.drain = cfg.username;
    };
    idr.kubernetes-drain-controller.migrationAdmission = admission.resources;
    idr.kubernetes-drain-controller.infrastructure = map (r: {resources = [r];}) admission.resources;
    idr.kubernetes-drain-controller.resources =
      [
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata = {
            inherit name;
            namespace = "kube-system";
          };
          data.version = "1";
        }
      ]
      ++ grant "" ([
          (rule "" ["nodes"] ["get" "list" "patch"])
          (rule "" ["pods"] ["list"])
          (rule "" ["pods/eviction"] ["create"])
          (rule "apps" ["replicasets" "statefulsets"] ["get"])
          (rule "apps" ["daemonsets"] ["get" "list"])
        ]
        ++ lib.optionals (csi && cfg.storageClasses == {}) [
          (rule "storage.k8s.io" ["csinodes"] ["get"])
          (rule "storage.k8s.io" ["volumeattachments"] ["list"])
        ]
        ++ lib.optionals (cfg.storageClasses != {}) [
          (rule "" ["persistentvolumeclaims" "persistentvolumes"] ["get"])
          (rule "storage.k8s.io" ["storageclasses" "csidrivers" "csinodes"] ["get"])
          (rule "storage.k8s.io" ["volumeattachments"] ["list"])
        ])
      ++ lib.concatMap (ns:
        grantNamed "idr-worker-migrations" ns [
          (rule "kubevirt.io" ["virtualmachines"] ["get" "patch"])
          (rule "kubevirt.io" ["virtualmachineinstances"] ["get" "list" "patch"])
          (rule "kubevirt.io" ["virtualmachineinstancemigrations"] ["get" "list" "create"])
          (rule "policy" ["poddisruptionbudgets"] ["list"])
        ]) (lib.unique cfg.kubevirtNamespaces)
      ++ grant "kube-node-lease" [(rule "coordination.k8s.io" ["leases"] ["get" "list"])]
      ++ grant "kube-system" [
        ((rule "" ["configmaps"] ["get" "patch"]) // {resourceNames = [name];})
        # A drain has to tell a cluster without Pod isolation from one whose
        # policy it may not read.
        ((rule "" ["configmaps"] ["get"]) // {resourceNames = ["idr-pod-isolation"];})
      ];
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.telemetry.metrics.drain = {
      format = "prometheus";
      file = "/run/${unit}/metrics.prom";
    };
    idr.telemetry.alerts.idr-kubernetes-drain.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    process.argv = [exe "serve" (toString settings)];
    systemd.service = {
      serviceConfig = {
        SupplementaryGroups = lib.unique (map (s: s.group) secrets);
        RuntimeDirectory = unit;
        # IdrKubernetesRolloutStale needs the last metrics of a controller that is down.
        RuntimeDirectoryPreserve = "yes";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
