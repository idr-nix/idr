pkgs: {
  spec ? {},
  # For each guest namespace, whether guests can attach file system volumes
  # while they run (hotplug).
  guests ? {},
}: let
  inherit (pkgs) lib;
  package = pkgs.callPackage ./package.nix {};
  paths = import ./paths.nix;
  customize = spec.customizeComponents or {};
  handler = {
    resourceType = "DaemonSet";
    resourceName = "virt-handler";
    type = "strategic";
    patch = builtins.toJSON {
      spec.template = {
        metadata.annotations = {
          "idr.io/daemon-maintenance" = "true";
          "idr.io/disposable-empty-dir" = "true";
        };
        spec = {
          containers = [
            {
              name = "virt-handler";
              env = [
                {
                  name = "VIRT_IN_CONTAINER";
                  value = "true";
                }
              ];
              volumeMounts = [
                {
                  name = "idr-pci";
                  mountPath = "/sys/bus/pci/devices";
                  readOnly = true;
                }
                # With its private copies of Pod volumes, a handler that
                # started later would keep devices busy after their unmount.
                {
                  name = "kubelet-pods";
                  mountPath = "/pods";
                  mountPropagation = "HostToContainer";
                }
              ];
            }
          ];
          volumes = [
            {
              name = "idr-pci";
              hostPath = {
                path = paths.idr-pci;
                type = "Directory";
              };
            }
          ];
        };
      };
    };
  };
  infra = spec.infra.nodePlacement or null;
  capability = "kubevirt";
  label = "idr.io.node-restriction.kubernetes.io/${capability}";
  versionAnnotation = "idr.io/kubevirt-version";
  placement = spec.workloads.nodePlacement.nodeSelector.${label} or null;
  pci = spec.configuration.permittedHostDevices.pciHostDevices or [];
  controller = "system:serviceaccount:kubevirt:kubevirt-controller";
  grants = lib.mapAttrs (_: {hotplug ? false}: {inherit hotplug;}) guests;
  # Bootstrap recognizes the Pods that the controller creates in the guest
  # namespaces by their shape.
  created = namespaces:
    map (namespace: {
      inherit namespace;
      requester = controller;
    })
    namespaces;
in rec {
  inherit (package) images;
  # The handler and the launchers it enters have to share the worker's user
  # namespace. KubeVirt cannot give a launcher one of its own.
  hostUsers = [
    {
      inherit (resource.metadata) namespace;
      serviceAccount = "kubevirt-handler";
    }
  ];
  launchers = created (lib.attrNames grants);
  hotplug = created (lib.attrNames (lib.filterAttrs (_: guest: guest.hotplug) grants));
  # KubeVirt's controller, handlers and API all write in the guest namespaces.
  # The API marks a guest for migration when a drain evicts its launcher. RBAC
  # limits what each account can do.
  state.namespaces =
    lib.mapAttrs (_: _: {
      groups = ["system:serviceaccounts:${resource.metadata.namespace}"];
      # `restricted` refuses launchers, which by default set no seccomp profile.
      podSecurity = lib.mkDefault "baseline";
    })
    grants;
  # Workers that import kubevirt-worker prove these to the drain controller.
  capabilities = [capability];
  # Admission isolates a launcher outside the guest namespaces. The handler
  # could not work in it, and the guest would wait without an explanation.
  launcherPolicy = let
    metadata.name = "idr-kubevirt-launchers";
    apiVersion = "admissionregistration.k8s.io/v1";
  in [
    {
      inherit apiVersion metadata;
      kind = "ValidatingAdmissionPolicy";
      spec = {
        failurePolicy = "Fail";
        matchConstraints.resourceRules = [
          {
            apiGroups = [""];
            apiVersions = ["v1"];
            operations = ["CREATE"];
            resources = ["pods"];
          }
        ];
        matchConditions = [
          {
            name = "launcher";
            expression = ''request.userInfo.username == ${builtins.toJSON controller} && has(object.metadata.labels) && "kubevirt.io" in object.metadata.labels && object.metadata.labels["kubevirt.io"] == "virt-launcher"'';
          }
        ];
        validations = [
          {
            expression = "!has(object.spec.hostUsers) || object.spec.hostUsers";
            message = "List this namespace in the guests argument of the KubeVirt declaration";
          }
        ];
      };
    }
    {
      inherit apiVersion metadata;
      kind = "ValidatingAdmissionPolicyBinding";
      spec = {
        policyName = metadata.name;
        validationActions = ["Deny"];
      };
    }
  ];
  # KubeVirt updates by one minor release at a time. The namespace is the
  # first object of the operator's manifest and carries its release, so the
  # policy refuses a skip before anything of the new operator is applied.
  # Without a KubeVirt resource or kind yet, the policy admits everything.
  versionPolicy = let
    metadata.name = "idr-kubevirt-version";
    apiVersion = "admissionregistration.k8s.io/v1";
    release = version: "${version}.matches('^v[0-9]+[.][0-9]+[.]') ? ${version}.substring(1).split('.') : []";
  in [
    {
      inherit apiVersion metadata;
      kind = "ValidatingAdmissionPolicy";
      spec = {
        failurePolicy = "Ignore";
        paramKind = {inherit (resource) apiVersion kind;};
        matchConstraints.resourceRules = [
          {
            apiGroups = [""];
            apiVersions = ["v1"];
            operations = ["UPDATE"];
            resources = ["namespaces"];
            resourceNames = [resource.metadata.namespace];
          }
        ];
        variables = [
          {
            name = "running";
            expression = "has(params.status) && has(params.status.observedKubeVirtVersion) ? params.status.observedKubeVirtVersion : ''";
          }
          {
            name = "declared";
            expression = "has(object.metadata.annotations) && '${versionAnnotation}' in object.metadata.annotations ? object.metadata.annotations['${versionAnnotation}'] : ''";
          }
          {
            name = "from";
            expression = release "variables.running";
          }
          {
            name = "to";
            expression = release "variables.declared";
          }
        ];
        validations = [
          {
            expression = "variables.from.size() < 2 || variables.to.size() < 2 || variables.to[0] != variables.from[0] || int(variables.to[1]) <= int(variables.from[1]) + 1";
            messageExpression = "'KubeVirt ' + variables.declared + ' skips a minor release after ' + variables.running + ', which the cluster runs. Deploy each release in between first, until status.observedKubeVirtVersion of the KubeVirt resource shows it.'";
          }
        ];
      };
    }
    {
      inherit apiVersion metadata;
      kind = "ValidatingAdmissionPolicyBinding";
      spec = {
        policyName = metadata.name;
        paramRef = {
          inherit (resource.metadata) name namespace;
          parameterNotFoundAction = "Allow";
        };
        validationActions = ["Deny"];
      };
    }
  ];
  infrastructure = [
    {resources = versionPolicy;}
    {
      files = [operator];
      resources = launcherPolicy;
      inherit hostUsers launchers hotplug;
    }
    {resources = [resource];}
  ];
  operator =
    pkgs.runCommand "kubevirt-operator.yaml" {
      release = "v${package.version}";
      placement = builtins.toJSON infra;
      expression = lib.concatStringsSep " | " ([
          ''(select(.kind == "Namespace") | .metadata.annotations["${versionAnnotation}"]) = strenv(release)''
        ]
        ++ lib.optional (infra != null) ''
          (select(.kind == "Deployment" and .metadata.name == "virt-operator") | .spec.template.spec) |=
            (del(.affinity.nodeAffinity) | del(.tolerations) | . * env(placement))
        '');
    } ''
      ${lib.getExe pkgs.yq-go} -P "$expression" ${package.operator} > "$out"
    '';
  resource = {
    apiVersion = "kubevirt.io/v1";
    kind = "KubeVirt";
    metadata = {
      name = "kubevirt";
      namespace = "kubevirt";
    };
    spec =
      {imagePullPolicy = "IfNotPresent";}
      // (lib.recursiveUpdate spec {
        # The API prunes null at any level of the placement tree.
        workloads.nodePlacement.nodeSelector.${label} =
          if placement == null
          then "enabled"
          else placement;
      })
      // {
        customizeComponents =
          customize
          // {
            patches = (customize.patches or []) ++ [handler];
          };
      };
  };
  managedInfrastructure = {
    "kubevirt/virt-handler" = {
      kind = "virt-handler";
      serviceAccount = "kubevirt-handler";
      hostPaths = paths;
      deviceResources =
        ["devices.kubevirt.io/kvm" "devices.kubevirt.io/tun" "devices.kubevirt.io/vhost-net"]
        ++ lib.unique (map (d: d.resourceName) (lib.filter (d: !(d.externalResourceProvider or false)) pci));
    };
  };
}
