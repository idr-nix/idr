# Public policy objects for Pod user namespaces. Bootstrap alone decides the
# phase in the parameter object. The rollout controller can only advance it
# from preparing to enforced.
{
  lib,
  cfg,
}: let
  inherit (cfg) controller;
  json = builtins.toJSON;
  admission = "admissionregistration.k8s.io/v1";
  rbac = "rbac.authorization.k8s.io";
  name = "idr-pod-isolation";
  namespace = "idr-isolation";
  probe = "idr-isolation-probe";
  label = json "idr.io.node-restriction.kubernetes.io/user-namespaces";
  evidence = "idr.io/isolation-policy";
  marker = "idr.io/isolation-exception";
  lock = "idr.io/replacement-lock";
  mine = "request.userInfo.username == ${json controller}";

  accounts = prefix: declared:
    lib.mapAttrs' (ns: entries:
      lib.nameValuePair "${prefix}.${ns}" (
        if lib.any (e: e.serviceAccount == null) entries
        then "*"
        else lib.concatStringsSep "," (lib.naturalSort (lib.unique (map (e: e.serviceAccount) entries)))
      ))
    (lib.groupBy (e: e.namespace) declared);
  exceptions = accounts "exempt" cfg.hostUsers // accounts "devices" cfg.rawDevices;
  owners = lib.mapAttrs' (ns: entries:
    lib.nameValuePair "owners.${ns}" (lib.concatStringsSep "," (lib.naturalSort (lib.unique (map (o: "${o.apiGroup}/${o.resource}/${o.kind}") entries)))))
  (lib.groupBy (o: o.namespace) cfg.customOwners);
  requested = prefix: declared:
    lib.mapAttrs' (ns: entries:
      lib.nameValuePair "${prefix}.${ns}" (lib.concatStringsSep "," (lib.naturalSort (lib.unique (map (e: e.requester) entries)))))
    (lib.groupBy (e: e.namespace) declared);
  creators = requested "hotplug" cfg.hotplug // requested "launchers" cfg.launchers;
  requesters = lib.mapAttrs' (name: lib.nameValuePair "requester.${name}") cfg.requesters;
  declared =
    {
      version = "1";
      # Other controllers can still request replacements without isolation.
      rollout =
        if cfg.enable
        then cfg.rollout
        else "off";
    }
    // requesters
    // exceptions
    // creators
    // owners;

  account = pod: ''(has(${pod}.serviceAccountName) && ${pod}.serviceAccountName != "" ? ${pod}.serviceAccountName : "default")'';
  exempt = pod: ''("exempt." + request.namespace) in params.data && (params.data["exempt." + request.namespace] == "*" || ${account pod} in params.data["exempt." + request.namespace].split(","))'';
  # Pods of KubeVirt's controller that its handler enters, and that therefore
  # share the worker's users. Recognize them by who creates them and by their
  # form, since any writer in the namespace can select an account.
  created = prefix: form: let
    key = ''("${prefix}." + request.namespace)'';
  in ''(${key} in params.data && request.userInfo.username in params.data[${key}].split(",") && !has(object.spec.hostUsers) && ${form})'';
  exception = "(${lib.concatStringsSep " || " [
    # A hotplugged volume, attached through a Pod that names no ServiceAccount
    (created "hotplug" (import ../kubevirt/attachment.nix {inherit lib;}))
    (created "launchers" ''has(object.metadata.labels) && "kubevirt.io" in object.metadata.labels && object.metadata.labels["kubevirt.io"] == "virt-launcher"'')
  ]})";
  # The creator is known only at admission, so record the decision there. The
  # UID did not exist before these policies, so that no older Pod carries it.
  recorded = obj: ''(${obj} != null && has(${obj}.metadata.annotations) && "${marker}" in ${obj}.metadata.annotations ? ${obj}.metadata.annotations["${marker}"] : "")'';
  # Only a kubelet can create the API record of a static Pod. Admission has
  # no influence on the Pod itself.
  mirror = ''(request.userInfo.username.startsWith("system:node:") && has(object.metadata.annotations) && "kubernetes.io/config.mirror" in object.metadata.annotations)'';
  probing = ''(request.dryRun == true && request.namespace == ${json namespace} && has(object.metadata.name) && object.metadata.name == ${json probe})'';
  variables = lib.mapAttrsToList (name: expression: {inherit name expression;});
  rule = apiGroups: resources: operations: {
    inherit apiGroups resources operations;
    apiVersions = ["*"];
    scope = "Namespaced";
  };
  parameters = {
    paramKind = {
      apiVersion = "v1";
      kind = "ConfigMap";
    };
  };
  podRules.resourceRules = [((rule [""] ["pods"] ["CREATE"]) // {apiVersions = ["v1"];})];
  podVariables = excepted:
    variables {
      applies = ''params.data.phase == "enforced" && !${mirror} && !(${exempt "object.spec"}) && !${excepted}'';
      probe = probing;
    };
  policy = kind: name: spec: {
    inherit kind spec;
    apiVersion = admission;
    metadata = {inherit name;};
  };
  bound = kind: name: parameterized: spec: [
    (policy kind name ({failurePolicy = "Fail";} // spec // lib.optionalAttrs parameterized parameters))
    (policy "${kind}Binding" name ({policyName = name;}
      // lib.optionalAttrs (kind == "ValidatingAdmissionPolicy") {validationActions = ["Deny"];}
      // lib.optionalAttrs parameterized {
        paramRef = {
          name = "idr-pod-isolation";
          namespace = "kube-system";
          # Kubernetes checks for the parameter before matchConditions.
          # A missing policy must not block ordinary Pod creation or binding.
          parameterNotFoundAction =
            if lib.elem name ["idr-pod-isolation" "idr-pod-isolation-exception" "idr-raw-block"]
            then "Allow"
            else "Deny";
        };
      }))
  ];
  validating = bound "ValidatingAdmissionPolicy";
  report = digest: extra: ''"idr-isolation-probe validation=${digest} revision=" + params.data.revision + " phase=" + params.data.phase + ${extra}'';

  templates = digest: name: rules: path: let
    template = "object.${path}";
    pod = "${template}.spec";
    containers = field: {
      expression = "!variables.applies || !has(${pod}.${field}) || ${pod}.${field}.all(c, !has(c.volumeDevices) || size(c.volumeDevices) == 0)";
      message = "IDR Pod isolation does not allow raw block devices in ${path}.spec.${field}";
    };
  in
    validating name true {
      matchConstraints.resourceRules = rules;
      variables = variables {
        # Unrelated edits to an existing workload stay possible.
        applies = ''params.data.phase == "enforced" && !(${exempt pod}) && (oldObject == null || ${template} != oldObject.${path})'';
        probe = probing;
      };
      validations =
        [
          {
            expression = "!variables.applies || !has(${pod}.hostUsers) || ${pod}.hostUsers == false";
            message = "IDR Pod isolation requires ${path}.spec.hostUsers to be false or omitted";
          }
        ]
        ++ map (field: {
          expression = "!variables.applies || !has(${pod}.${field}) || ${pod}.${field} == false";
          message = "IDR Pod isolation requires ${path}.spec.${field} to be false or omitted";
        }) ["hostPID" "hostIPC" "hostNetwork"]
        ++ map containers ["containers" "initContainers"]
        ++ [
          {
            expression = "!variables.probe";
            message = "idr-isolation-probe";
            messageExpression = report digest ''""'';
          }
        ];
    };

  policies = digest:
    bound "MutatingAdmissionPolicy" name true {
      matchConstraints = podRules;
      reinvocationPolicy = "IfNeeded";
      variables = podVariables exception;
      mutations =
        map (expression: {
          patchType = "JSONPatch";
          jsonPatch = {inherit expression;};
        }) [
          ''variables.applies && !has(object.spec.hostUsers) ? [JSONPatch{op: "add", path: "/spec/hostUsers", value: false}] : []''
          ''variables.applies && !has(object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector", value: {${label}: "v1"}}] : []''
          ''variables.applies && has(object.spec.nodeSelector) && !(${label} in object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector/" + jsonpatch.escapeKey(${label}), value: "v1"}] : []''
          ''${exception} ? (has(object.metadata.annotations) ? [JSONPatch{op: "add", path: "/metadata/annotations/" + jsonpatch.escapeKey("${marker}"), value: params.metadata.uid}] : [JSONPatch{op: "add", path: "/metadata/annotations", value: {"${marker}": params.metadata.uid}}]) : []''
          ''variables.probe && has(object.metadata.annotations) ? [JSONPatch{op: "add", path: "/metadata/annotations/" + jsonpatch.escapeKey("${evidence}"), value: "${digest}"}] : []''
        ];
    }
    ++ validating name true {
      matchConstraints = podRules;
      # Without its record the Pod could not be told apart later.
      variables = podVariables "(${exception} && ${recorded "object"} == params.metadata.uid)";
      validations = [
        {
          expression = "!variables.applies || (has(object.spec.hostUsers) && object.spec.hostUsers == false)";
          message = "IDR Pod isolation requires spec.hostUsers to be false or omitted. An administrator can authorize trusted infrastructure.";
        }
        {
          expression = ''!variables.applies || (has(object.spec.nodeSelector) && ${label} in object.spec.nodeSelector && object.spec.nodeSelector[${label}] == "v1")'';
          message = "IDR Pod isolation reserves the node selector for workers that support user namespaces";
        }
        {
          expression = "!variables.probe";
          message = "idr-isolation-probe";
          messageExpression = report digest ''" mutation=" + (has(object.metadata.annotations) && "${evidence}" in object.metadata.annotations ? object.metadata.annotations["${evidence}"] : "none") + " hostUsers=" + (has(object.spec.hostUsers) ? string(object.spec.hostUsers) : "omitted") + " selected=" + string(has(object.spec.nodeSelector) && ${label} in object.spec.nodeSelector)'';
        }
      ];
    }
    ++ templates digest "${name}-templates" [
      (rule ["apps"] ["deployments" "statefulsets" "daemonsets"] ["CREATE" "UPDATE"])
      (rule ["batch"] ["jobs"] ["CREATE" "UPDATE"])
    ] "spec.template"
    ++ templates digest "${name}-cronjobs" [(rule ["batch"] ["cronjobs"] ["CREATE" "UPDATE"])] "spec.jobTemplate.spec.template"
    # Annotations can also change with a status or a binding. Any container
    # added or replaced in such a Pod would share the worker's users.
    ++ validating "${name}-exception" true {
      matchConstraints.resourceRules = [
        (rule [""] ["pods"] ["CREATE" "UPDATE"])
        (rule [""] ["pods/status" "pods/ephemeralcontainers" "pods/resize"] ["UPDATE"])
        (rule [""] ["pods/binding" "bindings"] ["CREATE"])
      ];
      matchConditions = [
        {
          name = "recorded";
          expression = ''${recorded "object"} != "" || ${recorded "oldObject"} != ""'';
        }
      ];
      validations = [
        {
          expression = ''request.operation == "CREATE" && request.resource.resource == "pods" && !has(request.subResource) ? (${exception} && ${recorded "object"} == params.metadata.uid) : ${recorded "object"} == ${recorded "oldObject"}'';
          message = "Only admission records the exception of a KubeVirt Pod";
        }
        {
          expression = ''request.operation == "CREATE" || object.spec == oldObject.spec'';
          message = "A KubeVirt Pod that shares the worker's users cannot change";
        }
      ];
    }
    ++ import ./raw-block.nix {inherit lib bound validating rule variables;}
    ++ validating "${name}-controller" false {
      matchConstraints.resourceRules = [
        (rule [""] ["pods"] ["CREATE"])
        (rule ["apps"] ["deployments"] ["CREATE"])
        (rule ["batch"] ["cronjobs"] ["CREATE"])
      ];
      matchConditions = [
        {
          name = "controller";
          expression = mine;
        }
      ];
      validations = [
        {
          expression = "request.dryRun == true";
          message = "The rollout controller can only preview workloads";
        }
      ];
    }
    ++ validating "${name}-phase" false {
      matchConstraints.resourceRules = [((rule [""] ["configmaps"] ["UPDATE" "DELETE"]) // {resourceNames = [name];})];
      matchConditions = [
        {
          name = "controller";
          expression = ''request.namespace == "kube-system" && ${mine}'';
        }
      ];
      validations = [
        {
          expression = ''request.operation == "UPDATE" && oldObject.data.phase == "preparing" && object.data.phase == "enforced" && object.data.all(k, k == "phase" || (k in oldObject.data && object.data[k] == oldObject.data[k])) && oldObject.data.all(k, k in object.data) && object.metadata.annotations == oldObject.metadata.annotations'';
          message = "The rollout controller can only start enforcement";
        }
      ];
    }
    ++ validating "${name}-requests" true {
      matchConstraints.resourceRules = [(rule ["idr.io"] ["podreplacements"] ["CREATE"])];
      validations = [
        {
          expression = ''object.spec.requester == "isolation" ? ${mine} : (("requester." + object.spec.requester) in params.data && params.data["requester." + object.spec.requester] == request.userInfo.username)'';
          message = "spec.requester must name the controller that creates the request";
        }
      ];
    }
    ++ validating "${name}-surge" false (let
      key = "idr.io/isolation-rollout";
      within = obj: "${obj}.spec.template.metadata.annotations";
      marked = obj: ''(has(${within obj}) && "${key}" in ${within obj} ? ${within obj}["${key}"] : "")'';
      # Both maps agree on every other key.
      equal = key: path: let
        kept = a: b: ''(!has(${a}) || ${a}.all(k, k == "${key}" || (has(${b}) && k in ${b} && ${a}[k] == ${b}[k])))'';
      in "${kept (path "object") (path "oldObject")} && ${kept (path "oldObject") (path "object")}";
      same = field: "(has(oldObject.${field}) == has(object.${field}) && (!has(object.${field}) || object.${field} == oldObject.${field}))";
      fields = ["spec.selector" "spec.updateStrategy" "spec.template.spec" "spec.template.metadata.labels" "spec.minReadySeconds" "spec.revisionHistoryLimit" "metadata.labels" "metadata.ownerReferences" "metadata.finalizers"];
    in {
      matchConstraints.resourceRules = [(rule ["apps"] ["daemonsets"] ["UPDATE"])];
      matchConditions = [
        {
          name = "controller";
          expression = mine;
        }
      ];
      validations = [
        {
          expression = lib.concatStringsSep " && " (map same fields
            ++ [
              (equal key within)
              # The API server counts template changes in this one.
              (equal "deprecated.daemonset.template.generation" (obj: "${obj}.metadata.annotations"))
              ''${marked "object"} != ""''
            ]);
          message = "The rollout controller can only start a DaemonSet's own rollout";
        }
      ];
    })
    ++ validating "${name}-lock" false (let
      ticket = obj: ''(${obj} != null && has(${obj}.metadata.annotations) && "${lock}" in ${obj}.metadata.annotations ? ${obj}.metadata.annotations["${lock}"] : "")'';
      same = field: "(has(oldObject.${field}) == has(object.${field}) && (!has(object.${field}) || object.${field} == oldObject.${field}))";
      kept = a: b: ''(!has(${a}.metadata.annotations) || ${a}.metadata.annotations.all(k, k == "${lock}" || (has(${b}.metadata.annotations) && k in ${b}.metadata.annotations && ${a}.metadata.annotations[k] == ${b}.metadata.annotations[k])))'';
    in {
      matchConstraints.resourceRules = [(rule ["apps"] ["statefulsets"] ["CREATE" "UPDATE" "DELETE"])];
      variables = variables {
        mine = mine;
        before = ticket "oldObject";
        after = ticket "object";
      };
      validations = [
        {
          expression = ''variables.mine || variables.before == variables.after || (request.operation == "DELETE" && variables.before == "")'';
          message = "Only the rollout controller can change a replacement lock";
        }
        {
          expression = ''variables.before == "" || (request.operation == "UPDATE" && object.spec == oldObject.spec)'';
          message = "This StatefulSet is locked while one of its Pods is replaced";
        }
        {
          expression = ''!variables.mine || (request.operation == "UPDATE" && object.spec == oldObject.spec && ${same "metadata.labels"} && ${same "metadata.ownerReferences"} && ${same "metadata.finalizers"} && ${kept "object" "oldObject"} && ${kept "oldObject" "object"})'';
          message = "The rollout controller can only change the replacement lock";
        }
        {
          expression = ''!(request.dryRun == true && variables.mine && variables.after == "probe")'';
          message = "idr-isolation-probe validation=${digest}";
        }
      ];
    });
  digest = builtins.hashString "sha256" (json (policies ""));

  definition = {
    apiVersion = "apiextensions.k8s.io/v1";
    kind = "CustomResourceDefinition";
    metadata.name = "podreplacements.idr.io";
    spec = {
      group = "idr.io";
      scope = "Namespaced";
      names = {
        kind = "PodReplacement";
        plural = "podreplacements";
        singular = "podreplacement";
      };
      versions = [
        {
          name = "v1";
          served = true;
          storage = true;
          subresources.status = {};
          additionalPrinterColumns =
            map ({
              name,
              path,
            }: {
              inherit name;
              type = "string";
              jsonPath = path;
            }) [
              {
                name = "Pod";
                path = ".spec.pod.name";
              }
              {
                name = "Requester";
                path = ".spec.requester";
              }
              {
                name = "Phase";
                path = ".status.phase";
              }
              {
                name = "Reason";
                path = ".status.reason";
              }
            ];
          schema.openAPIV3Schema = let
            string = maxLength: {
              type = "string";
              inherit maxLength;
            };
            required = value: value // {minLength = 1;};
          in {
            type = "object";
            required = ["spec"];
            properties = {
              spec = {
                type = "object";
                required = ["pod" "requester" "mode"];
                x-kubernetes-validations = [
                  {
                    rule = "self == oldSelf";
                    message = "A replacement request is immutable";
                  }
                ];
                properties = {
                  pod = {
                    type = "object";
                    required = ["name" "uid"];
                    properties = {
                      name = required (string 253);
                      uid = required (string 128);
                    };
                  };
                  requester = (required (string 63)) // {pattern = "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$";};
                  generation = string 256;
                  mode = {
                    type = "string";
                    enum = ["Replace" "Evict"];
                  };
                };
              };
              status = {
                type = "object";
                properties = {
                  phase = {
                    type = "string";
                    enum = ["Pending" "Evicting" "Replacing" "Done" "Blocked" "Refused"];
                  };
                  reason = string 63;
                  message = string 1024;
                  replacementUID = string 128;
                };
              };
            };
          };
        }
      ];
    };
  };

  grant = name: namespace: rules: let
    base = {
      apiVersion = "${rbac}/v1";
      metadata = {inherit name;} // lib.optionalAttrs (namespace != null) {inherit namespace;};
    };
    kind =
      if namespace == null
      then "ClusterRole"
      else "Role";
  in [
    (base // {inherit kind rules;})
    (base
      // {
        kind = "${kind}Binding";
        roleRef = {
          apiGroup = rbac;
          inherit name kind;
        };
        subjects = [
          {
            apiGroup = rbac;
            kind = "User";
            name = controller;
          }
        ];
      })
  ];
  allow = group: resources: verbs: {
    apiGroups = [group];
    inherit resources verbs;
  };
in {
  inherit name namespace;
  params = {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = {
      inherit name;
      namespace = "kube-system";
    };
    data =
      declared
      // {
        policy = digest;
        revision = builtins.hashString "sha256" (json {inherit declared digest;});
      };
  };
  resources =
    [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {
          name = namespace;
          labels."pod-security.kubernetes.io/enforce" = "restricted";
        };
      }
      {
        apiVersion = "v1";
        kind = "ServiceAccount";
        metadata = {
          name = "probe";
          inherit namespace;
        };
        automountServiceAccountToken = false;
      }
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "${name}-status";
          namespace = "kube-system";
        };
      }
      definition
    ]
    ++ policies digest;
  grants =
    grant name null [
      (allow "" ["pods"] ["get" "list" "create"])
      (allow "" ["pods/eviction"] ["create"])
      (allow "apps" ["deployments" "daemonsets" "replicasets" "statefulsets" "controllerrevisions"] ["get"])
      (allow "batch" ["jobs" "cronjobs"] ["list"])
      (allow "idr.io" ["podreplacements"] ["get" "list" "create" "delete"])
      (allow "idr.io" ["podreplacements/status"] ["patch"])
    ]
    ++ grant name "kube-system" [
      ((allow "" ["configmaps"] ["get" "patch"]) // {resourceNames = [name "${name}-status"];})
      (allow "coordination.k8s.io" ["leases"] ["list"])
    ]
    ++ grant name namespace [
      (allow "apps" ["deployments"] ["create"])
      (allow "batch" ["cronjobs"] ["create"])
    ]
    ++ lib.concatMap (ns: grant "${name}-lock" ns [(allow "apps" ["statefulsets"] ["patch"])]) (lib.unique cfg.statefulSetNamespaces)
    ++ lib.concatLists (lib.mapAttrsToList (ns: names:
      grant "${name}-surge" ns [((allow "apps" ["daemonsets"] ["patch"]) // {resourceNames = map baseNameOf names;})])
    (lib.groupBy dirOf (lib.unique cfg.daemonSets)))
    ++ lib.concatLists (lib.mapAttrsToList (ns: entries:
      grant "${name}-owners" ns (map (o: allow o.apiGroup [o.resource] ["get"]) entries))
    (lib.groupBy (o: o.namespace) cfg.customOwners));
}
