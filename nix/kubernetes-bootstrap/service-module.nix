top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-kubernetes-bootstrap;
  k = top.idr-lib.kubernetes;
  cfg = config.idr.kubernetes-bootstrap;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  secrets = k.apiSecrets cfg.api;
  targets = lib.unique (map (s: s.restartTarget) secrets);
  systemctl = lib.getExe' systemdPackage "systemctl";
  installed = "/etc/systemd/system/${unit}.service";
  # An early deployment can leave the NixOS lock file before multi-user
  # without running this unit's switch job.
  switched = "/run/nixos/${unit}-switch.started";
  recover = pkgs.writers.writeNu "kubernetes-bootstrap-recover" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [systemdPackage pkgs.util-linux])];
  } (builtins.readFile ./recover.nu);
  own = ''source="${unit}"'';
  alerts = {
    IdrKubernetesBootstrapFailed = {
      expr = "idr_kubernetes_bootstrap_run_failed{${own}} == 1";
      for = "15m";
      annotations.summary = "The last run of the Kubernetes bootstrap {{ $labels.source }} on {{ $labels.machine }} failed, and none has succeeded since. Its journal has the reason.";
    };
    IdrKubernetesBootstrapSlow = {
      expr = ''(idr_kubernetes_bootstrap_run_seconds{${own}} or idr_kubernetes_bootstrap_last_run_seconds{${own},outcome="unchanged"}) > ${toString (cfg.timeout / 2)}'';
      annotations.summary = "Kubernetes bootstrap {{ $labels.source }} on {{ $labels.machine }} took {{ $value | humanizeDuration }}, more than half of its timeout ({{ $labels.outcome }}).";
    };
    IdrKubernetesBootstrapCPU = {
      expr = "idr_kubernetes_bootstrap_run_cpu_seconds{${own}} > ${toString (cfg.timeout / 4)} or idr_kubernetes_bootstrap_last_run_cpu_seconds{${own}} > ${toString (cfg.timeout / 4)}";
      annotations.summary = "Kubernetes bootstrap {{ $labels.source }} on {{ $labels.machine }} used {{ $value | humanizeDuration }} of CPU time, more than a quarter of its timeout.";
    };
  };
  # Bootstrap deletes neither object. The policy judges the object, since
  # admission leaves request.name empty for the items of a collection delete.
  guard = let
    name = "idr-bootstrap-records";
    apiVersion = "admissionregistration.k8s.io/v1";
  in [
    {
      inherit apiVersion;
      kind = "ValidatingAdmissionPolicy";
      metadata = {inherit name;};
      spec = {
        failurePolicy = "Fail";
        matchConstraints = {
          namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
          resourceRules = [
            {
              apiGroups = [""];
              apiVersions = ["v1"];
              resources = ["configmaps"];
              operations = ["DELETE"];
              scope = "Namespaced";
            }
          ];
        };
        validations = [
          {
            expression = ''!(oldObject.metadata.name in ["idr-kubernetes-bootstrap", "idr-pod-isolation"])'';
            message = "The cluster depends on this object. Bootstrap needs its cluster record and the API needs the isolation settings to enforce Pod isolation.";
          }
        ];
      };
    }
    {
      inherit apiVersion;
      kind = "ValidatingAdmissionPolicyBinding";
      metadata = {inherit name;};
      spec = {
        policyName = name;
        validationActions = ["Deny"];
      };
    }
  ];
  inputs = pkgs.writers.writeJSON "bootstrap-inputs.json" {
    inherit (cfg) cluster grants states enrollment approvedReplacements;
    infrastructure =
      [
        {
          files = [];
          resources = guard;
        }
      ]
      ++ map (w: {inherit (w) files resources;}) cfg.infrastructure;
    isolation =
      if isolation == null
      then null
      else {
        inherit (isolation) params;
        policies = isolation.resources;
        access = isolation.grants;
      };
    inventories =
      lib.mapAttrs (_: i: {
        inherit (i) apiVersion plural;
        kindName = i.kind;
        objects = i.resources;
      })
      cfg.inventories;
  };
  isolation =
    if cfg.isolation.controller != null
    then
      import ./isolation.nix {
        inherit lib;
        cfg =
          cfg.isolation
          // {
            # A component brings its exceptions along with its manifests.
            hostUsers = lib.unique (cfg.isolation.hostUsers ++ lib.concatMap (w: w.hostUsers) cfg.infrastructure);
            hotplug = lib.unique (cfg.isolation.hotplug ++ lib.concatMap (w: w.hotplug) cfg.infrastructure);
            launchers = lib.unique (cfg.isolation.launchers ++ lib.concatMap (w: w.launchers) cfg.infrastructure);
          };
      }
    else null;
  namespace = types.addCheck (types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?") (s: builtins.stringLength s <= 63);
  plan =
    pkgs.runCommand "kubernetes-bootstrap.json" {
      nativeBuildInputs = [(pkgs.callPackage ./manifests {})];
    } ''
      ${program} prepare ${inputs} "$out"
    '';
  kubeconfig = k.kubeconfigFile pkgs cfg.api;
  check = mesh.declarations.bootstrap.check;
  # The bundles of each key of extension-apiserver-authentication.
  authorities = lib.filterAttrs (_: files: files != []) {
    client-ca-file = lib.concatMap (api:
      ["${api.clientCAFile}"]
      ++ lib.optional ((api.nodeAuthorities or null) != null) "${api.nodeAuthorities.client}")
    cfg.apiServers;
    requestheader-client-ca-file = lib.concatMap (api: lib.optional ((api.flags.requestheader-client-ca-file or null) != null) "${api.flags.requestheader-client-ca-file}") cfg.apiServers;
  };
  authenticationMetrics = "/run/${unit}-authentication/metrics.prom";
  authenticationAlerts = {
    IdrKubernetesUndeclaredAuthorities = {
      expr = "idr_kubernetes_bootstrap_undeclared_authorities{${own}} > 0";
      for = "30m";
      annotations.summary = "Aggregated APIs of {{ $labels.source }} trust {{ $value }} authorities in {{ $labels.key }} of extension-apiserver-authentication that no API server declares: an API server has not been deployed, or none has published the declared ones.";
    };
    IdrKubernetesAuthenticationFailing = {
      expr = "idr_kubernetes_bootstrap_authentication_failed{${own}} == 1";
      for = "30m";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} cannot remove undeclared authorities from extension-apiserver-authentication. Its journal has the reason.";
    };
  };
  args = [program "apply" (toString plan) (toString kubeconfig) (toString cfg.timeout)] ++ check;
  exceptions = types.listOf (types.submodule {
    options = {
      namespace = mkOption {
        type = namespace;
        description = "Namespace with trusted workload writers.";
      };
      serviceAccount = mkOption {
        type = types.nullOr (types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?");
        default = null;
        description = "ServiceAccount of the infrastructure. Null covers the whole namespace.";
      };
    };
  });
  attachments = types.listOf (types.submodule {
    options = {
      namespace = mkOption {
        type = namespace;
        description = "Namespace of the virtual machines.";
      };
      requester = mkOption {
        type = types.strMatching "[^,]+";
        description = "API username of KubeVirt's controller.";
        example = "system:serviceaccount:kubevirt:kubevirt-controller";
      };
    };
  });
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [preset telemetry];

  options.idr.kubernetes-bootstrap = {
    cluster = mkOption {
      type = types.nonEmptyStr;
      description = "Stable identity of the cluster, shared with the worker registry.";
    };
    api = mkOption {
      type = k.types.api;
      description = "Management API endpoint and dedicated privileged client credentials.";
    };
    states = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          bundle = mkOption {
            type = types.package;
            description = "The declaration's `bootstrap`, with its namespaces, admission policies and grants. They are installed with administrator rights.";
          };
          allowed = mkOption {
            type = types.nullOr (types.submodule {
              options = {
                namespaces = mkOption {
                  type = types.listOf (types.strMatching "[a-z0-9][-a-z0-9]*[*]?");
                  example = ["shop" "shop-*"];
                  description = "Namespaces that it can declare. A `*` at the end stands for any ending.";
                };
                podSecurity = mkOption {
                  type = types.enum ["restricted" "baseline" "privileged"];
                  default = "restricted";
                  description = "The most relaxed Pod Security level of its namespaces.";
                };
              };
            });
            default = null;
            description = "Limits for a declaration that others maintain. The machine is not built if it declares more. Null allows everything that a declaration can have. Take the bundle from a declaration that you evaluate with IDR's module. The grants and policies in a ready-made bundle from others are not checked.";
          };
        };
      });
      default = {};
      example = lib.literalExpression ''{blue.bundle = control.publish.idr.kubernetes-state.bootstrap;}'';
      description = "Kubernetes state declarations by their `name`. Each has a publisher of its own, and no two have a namespace in common.";
    };
    apiServers = mkOption {
      type = types.listOf (types.submodule {
        freeformType = types.attrsOf types.raw;
        options = {
          clientCAFile = mkOption {
            type = types.path;
            description = "As the API server's.";
          };
          flags = mkOption {
            type = types.attrsOf types.raw;
            default = {};
            description = "As the API server's, of which `requestheader-client-ca-file` counts.";
          };
        };
      });
      default = [];
      example = lib.literalExpression "[control.api.idr.kube-apiserver]";
      description = "The `idr.kube-apiserver` configurations of the cluster's API servers. API servers add the authorities that they trust to the ConfigMap `extension-apiserver-authentication` for aggregated APIs, and never remove one that has not expired. Every few minutes bootstrap removes those that none of these configurations contains.";
    };
    enrollment = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = "Public bootstrap package generated by the worker registrar.";
    };
    grants = mkOption {
      type = types.listOf types.attrs;
      default = [];
      description = "Additional public RBAC resources and the optional create-only worker drain lock from the drain controller.";
    };
    approvedReplacements = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "UIDs of reviewed replacements of recorded grants or infrastructure that bootstrap may take over. Remove the approval after a successful deployment.";
    };
    infrastructure = mkOption {
      type = types.listOf (types.submodule {
        options = {
          files = mkOption {
            type = types.listOf types.path;
            default = [];
            description = "Public JSON or multi-document YAML manifests, or directories of such files in filename order.";
          };
          resources = mkOption {
            type = types.listOf types.attrs;
            default = [];
            description = "Native public Kubernetes objects to install after the files in this wave.";
          };
          hostUsers = mkOption {
            type = exceptions;
            default = [];
            description = "Accounts of this infrastructure whose Pods have to share the worker's user namespace. Bootstrap grants them together with `isolation.hostUsers` before the first wave.";
          };
          hotplug = mkOption {
            type = attachments;
            default = [];
            description = "As `isolation.hotplug`, for a KubeVirt installation in this infrastructure.";
          };
          launchers = mkOption {
            type = attachments;
            default = [];
            description = "As `isolation.launchers`, for a KubeVirt installation in this infrastructure.";
          };
        };
      });
      default = [];
      description = "Ordered waves of trusted infrastructure to install and update before granting access. Objects that a later declaration leaves out are withdrawn if they hold no data. Keep credentials outside these public inputs.";
    };
    inventories = mkOption {
      type = types.attrsOf (types.submodule ({config, ...}: {
        options = {
          apiVersion = mkOption {
            type = types.strMatching "[a-z0-9.-]+/[a-z0-9]+";
            description = "API version of all objects in this inventory.";
          };
          kind = mkOption {
            type = types.nonEmptyStr;
            description = "Kind of all objects in this inventory.";
          };
          plural = mkOption {
            type = types.strMatching "[a-z0-9]+";
            default = lib.toLower config.kind + "s";
            defaultText = lib.literalExpression "lib.toLower kind + \"s\"";
            description = "Plural resource name of the kind in the API.";
          };
          resources = mkOption {
            type = types.listOf types.attrs;
            description = "Complete list of the objects. An attribute set `{__idrNamespaceUID = \"name\";}` inside an object becomes the UID of that live namespace.";
          };
        };
      }));
      default = {};
      description = "Objects to install after the infrastructure and to withdraw once a completed declaration omits them. Objects of other origin stay untouched. Declare an empty list to withdraw all.";
    };
    # A submodule leaves the value unevaluated until it is used. Another
    # service of the same machine can then supply it.
    isolation = mkOption {
      type = types.submodule {
        options = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Give every ordinary Pod its own user namespace. Turning it off ends the rollout and restores Kubernetes defaults for new Pods. Isolated Pods keep running.";
          };
          controller = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "API username of the worker drain controller, which verifies admission and replaces Pods.";
          };
          daemonSets = mkOption {
            type = types.listOf (types.strMatching "[a-z0-9.-]+/[a-z0-9.-]+");
            default = [];
            description = "DaemonSets by namespace/name, outside the cluster's state declarations, whose own rollout the controller may start to replace their Pods. The drain controller's `isolation` lists those it manages.";
          };
          hostUsers = mkOption {
            type = exceptions;
            default = [];
            description = "Trusted infrastructure whose Pods can share the worker's user namespace. Prefer dedicated accounts. Anyone who writes workloads in the namespace can select them.";
          };
          rawDevices = mkOption {
            type = exceptions;
            default = [];
            description = "Accounts whose raw block volumes come from other drivers than RBD. Their Pods need a worker with host isolation, but not its raw RBD support.";
          };
          hotplug = mkOption {
            type = attachments;
            default = [];
            description = "Guest namespaces where the Pods through which KubeVirt attaches hotplugged volumes share the worker's user namespace. Covers only Pods that this controller creates in the form it uses for attachments. The namespace's ServiceAccounts gain nothing.";
          };
          launchers = mkOption {
            type = attachments;
            default = [];
            description = "Guest namespaces where KubeVirt's launchers, which run the virtual machines, share the worker's user namespace. Covers only Pods with the label `kubevirt.io=virt-launcher` that this controller creates. The namespace's ServiceAccounts gain nothing.";
          };
          rollout = mkOption {
            type = types.enum ["staged" "immediate"];
            default = "staged";
            description = "On an existing cluster, wait for enough eligible workers before enforcing isolation, or enforce at once.";
          };
          customOwners = mkOption {
            type = types.listOf (types.submodule {
              options = {
                namespace = mkOption {
                  type = namespace;
                  description = "Namespace of the custom resource and its Pods.";
                };
                apiGroup = mkOption {
                  type = types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?";
                  description = "API group of the owner.";
                };
                kind = mkOption {
                  type = types.strMatching "[A-Za-z0-9]+";
                  description = "Kind of the owner.";
                };
                resource = mkOption {
                  type = types.strMatching "[a-z0-9]+";
                  description = "Plural resource name of the owner in the API.";
                };
              };
            });
            default = [];
            description = "Custom controllers that safely recreate interchangeable Pods after an eviction. Worker drains evict their Pods, and the initial rollout and the requests of other controllers replace them. The rollout reports Pods of other custom controllers for manual replacement.";
          };
          statefulSetNamespaces = mkOption {
            type = types.listOf namespace;
            default = [];
            description = "Namespaces outside the cluster's state declarations where the rollout may briefly lock an OnDelete StatefulSet while it replaces a Pod.";
          };
          requesters = mkOption {
            type = types.attrsOf types.nonEmptyStr;
            default = {};
            description = "API usernames of other controllers that request Pod replacements, by the name in `spec.requester`.";
          };
          wait = mkOption {
            type = types.enum ["prepared" "enforced" "migrated"];
            default = "enforced";
            description = "How far a deployment waits for the rollout: installation of the policy, enforcement on every API server, or completion of the automatic replacements too. In a staged rollout, `enforced` also ends while the rollout waits only for workers that support isolation. Enforcement then follows in the background.";
          };
          waitForRevocation = mkOption {
            type = types.bool;
            default = true;
            description = "Wait until the Pods of a withdrawn exception have stopped, and fail the deployment if their replacements are rejected.";
          };
          timeoutSeconds = mkOption {
            type = types.ints.positive;
            default = 900;
            description = "Seconds a deployment waits for the rollout after bootstrap completes.";
          };
        };
      };
      default = {};
      description = "User namespaces for Pods and their rollout. Take the drain controller's `isolation`, with further settings added as needed.";
    };
    timeout = mkOption {
      type = types.ints.positive;
      default = 180;
      description = "Seconds to wait for election and completion of a bootstrap deployment.";
    };
  };

  config = {
    assertions = [
      {
        assertion = mesh.enable && secrets != [];
        message = "Kubernetes bootstrap needs a dedicated mesh ID and authenticated API client.";
      }
      {
        assertion = !cfg.isolation.enable || cfg.isolation.controller != null;
        message = "Set idr.kubernetes-bootstrap.isolation to the worker drain controller's `isolation`. It rolls out Pod isolation.";
      }
      {
        assertion = cfg.states != {} || cfg.enrollment != null || cfg.infrastructure != [];
        message = "Supply a Kubernetes state, worker enrollment or infrastructure bundle.";
      }
    ];
    idr.mesh.dependencies = k.meshPeers [cfg.api.server];
    idr.mesh.dependents = ["apply" "switch"];
    idr.mesh.declarations.bootstrap = {
      file = plan;
      lease = "bootstrap";
    };
    # A partitioned candidate must yield while its peer can still reach the API.
    idr.mesh.healthChecks.bootstrap-api = {
      exec = [program "probe" (toString kubeconfig)];
      successThreshold = 1;
      failureThreshold = 1;
      timeoutSeconds = 5;
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts-units.apply = targets;
    idr.telemetry.metrics.runs = {
      format = "prometheus";
      file = "/run/${unit}/metrics.prom";
    };
    idr.telemetry.metrics.install = {
      format = "prometheus";
      file = "/run/${unit}/install.prom";
    };
    idr.telemetry.alerts.idr-kubernetes-bootstrap.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    process.argv = args;
    # A mesh declaration is proposed and its lease held only while the
    # main unit is active. Exit releases the lease to the next candidate.
    systemd.service = {
      wantedBy = lib.mkOverride 900 [];
      path = [pkgs.kubectl];
      environment.HOME = "/tmp";
      onFailure = ["${unit}-recover.service"];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        SupplementaryGroups = lib.unique (map (s: s.group) secrets);
        Restart = "no";
        # The metrics of the last run outlive it.
        RuntimeDirectory = unit;
        RuntimeDirectoryPreserve = "yes";
      };
    };
    systemd.services.apply = {
      description = "Wait for Kubernetes bootstrap of ${cfg.cluster}";
      wants = targets;
      after = targets;
      restartTriggers = [args];
      onFailure = ["${unit}-recover.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "+${systemctl} start --wait -- ${unit}.service";
        TimeoutStartSec = cfg.timeout + 30;
      };
    };
    # Queue the boot job outside the transaction that starts local API
    # endpoints. On a switch join even a newly installed service's job.
    systemd.services.boot = {
      wantedBy = ["multi-user.target"];
      after = ["multi-user.target"];
      unitConfig = {
        DefaultDependencies = false;
        ConditionFileNotEmpty = installed;
        ConditionPathExists = "!${switched}";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "+${systemctl} start --no-block -- ${unit}-apply.service";
      };
    };
    # At boot or when a renewed certificate restarts a run, the API can be
    # away for longer than the run waits.
    systemd.services.recover = {
      description = "Repeat runs of ${unit} that did not finish";
      # It waits while a switch runs, so a switch must not wait for it.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "+${recover} ${unit}";
        TimeoutStartSec = "infinity";
      };
    };
    systemd.services.switch = {
      wantedBy = ["multi-user.target"];
      unitConfig.ConditionFileNotEmpty = installed;
      serviceConfig = {
        Type = "oneshot";
        ExecCondition = "${systemctl} is-active --quiet sysinit-reactivation.target";
        ExecStartPre = "+${pkgs.coreutils}/bin/touch ${switched}";
        # The look for damage can run in the background. The separate wait
        # for Pod isolation still needs the API.
        ExecStart = [
          "+${systemctl} start -- ${unit}-apply.service"
          "+${systemctl} start --no-block -- ${unit}.service"
        ];
        TimeoutStartSec = cfg.timeout + 40;
      };
    };
    # The publisher does not wait for this unit. A rollout can depend on the
    # corrected templates that it applies.
    systemd.services.isolation = {
      enable = cfg.isolation.controller != null;
      description = "Wait for Pod isolation of ${cfg.cluster}";
      wantedBy = ["multi-user.target"];
      wants = targets;
      after = targets ++ ["${unit}-apply.service" "${unit}-switch.service"];
      unitConfig = {
        ConditionFileNotEmpty = installed;
        # The rollout pauses while a worker is in maintenance. If it is one
        # on this machine, its deployment starts this wait afterwards.
        ConditionPathExists = "!/run/idr-kubernetes-drain/hold-publishers";
      };
      path = [pkgs.kubectl];
      environment.HOME = "/tmp";
      serviceConfig = {
        Type = "oneshot";
        Restart = "no";
        DynamicUser = true;
        SupplementaryGroups = lib.unique (map (s: s.group) secrets);
        # At boot, bootstrap runs later. If it failed, so has the deployment,
        # and its policy would never appear here.
        ExecCondition = "${systemctl} is-active --quiet ${unit}-apply.service";
        ExecStart = lib.escapeShellArgs [program "wait" plan kubeconfig cfg.isolation.wait (lib.boolToString cfg.isolation.waitForRevocation) (toString cfg.isolation.timeoutSeconds)];
        TimeoutStartSec = cfg.isolation.timeoutSeconds + 30;
      };
    };
    idr.network.units = ["isolation" "authentication"];
    systemd.services.authentication = {
      enable = authorities != {};
      description = "Remove undeclared authorities of ${cfg.cluster} from extension-apiserver-authentication";
      path = [pkgs.kubectl];
      environment.HOME = "/tmp";
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        SupplementaryGroups = lib.unique (map (s: s.group) secrets);
        RuntimeDirectory = "${unit}-authentication";
        RuntimeDirectoryPreserve = true;
        ExecStart = lib.escapeShellArgs [program "authentication" (pkgs.writers.writeJSON "authorities.json" authorities) kubeconfig authenticationMetrics];
      };
    };
    # API servers that a deployment has not reached yet add their authorities
    # again, so this repeats.
    systemd.timers.authentication = {
      enable = authorities != {};
      wantedBy = ["timers.target"];
      timerConfig = {
        OnActiveSec = "1min";
        OnUnitActiveSec = "5min";
      };
    };
    idr.telemetry.metrics.authentication = lib.mkIf (authorities != {}) {
      format = "prometheus";
      file = authenticationMetrics;
    };
    idr.telemetry.alerts.idr-kubernetes-authentication = lib.mkIf (authorities != {}) {
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) authenticationAlerts;
    };
  };
}
