# Admission of the Pods that a binding attaches, of the workloads that create
# them, and of the bindings themselves. The worker authorizes each attachment
# on its own: these policies place and shape a Pod, and refuse early.
{
  lib,
  # Kubernetes users of bootstrap, the binding controller and those that
  # preview Pod creation for safe replacements.
  installer,
  controller,
  # Every namespace that a binding can name.
  namespaces,
  maintenance,
  dns,
  scheduleCapacity,
}: let
  names = import ./names.nix;
  q = builtins.toJSON;
  apiVersion = "admissionregistration.k8s.io/v1";
  workloadControllers =
    ["system:kube-controller-manager"]
    ++ map (name: "system:serviceaccount:kube-system:${name}") ["cronjob-controller" "daemon-set-controller" "deployment-controller" "job-controller" "replicaset-controller" "replication-controller" "statefulset-controller"];
  user = "request.userInfo.username";
  lists = ["containers" "initContainers"];
  every = lists ++ ["ephemeralContainers"];
  each = spec: kinds: f: lib.concatMapStringsSep " && " (kind: "(!has(${spec}.${kind}) || ${spec}.${kind}.all(c, ${f}))") kinds;
  account = spec: ''(has(${spec}.serviceAccountName) && ${spec}.serviceAccountName != "" ? ${spec}.serviceAccountName : "default")'';
  # A key of an object that may have no such map.
  entry = holder: field: key: ''(has(${holder}.${field}) && ${key} in ${holder}.${field} ? ${holder}.${field}[${key}] : "")'';
  approved = "has(params.status) && has(params.status.approval) && has(params.status.observedGeneration) && params.status.approval.generation == params.metadata.generation";
  live = {
    name = "live";
    expression = "!has(params.metadata.deletionTimestamp)";
  };
  matches = spec: {
    name = "account";
    expression = "params.spec.namespace == request.namespace && params.spec.serviceAccountName == ${account spec}";
  };
  # In order: an expression sees the variables before it.
  variables = lib.concatMap (lib.mapAttrsToList (name: expression: {inherit name expression;}));
  bindings = {
    apiVersion = names.apiVersion;
    kind = "PodMeshBinding";
  };
  # An API server evaluates a policy once per parameter. Pods elsewhere cost
  # nothing, and those of a bound namespace see only its own mesh bindings. A
  # new one applies to the next Pod. Without any, Pods are left alone.
  perNamespace = name: extra:
    map (namespace: {
      name = "${name}.${namespace}";
      spec =
        extra
        // {
          policyName = name;
          matchResources.namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
          paramRef = {
            selector.matchLabels.${names.namespace} = namespace;
            parameterNotFoundAction = "Allow";
          };
        };
    })
    namespaces;
  pods = operations: resources: {
    resourceRules = [
      {
        inherit operations resources;
        apiGroups = [""];
        apiVersions = ["v1"];
        scope = "Namespaced";
      }
    ];
  };
  policy = kind: name: spec: uses:
    [
      {
        inherit apiVersion kind;
        metadata = {inherit name;};
        spec = spec // {failurePolicy = "Fail";};
      }
    ]
    ++ map (use: {
      inherit apiVersion;
      kind = "${kind}Binding";
      metadata = {inherit (use) name;};
      inherit (use) spec;
    })
    uses;
  deny.validationActions = ["Deny"];
  everywhere = name: extra: [
    {
      inherit name;
      spec = deny // extra // {policyName = name;};
    }
  ];
  validating = name: spec: extra: policy "ValidatingAdmissionPolicy" name spec (everywhere name extra);

  label = ''"${names.protectedLabel}/pod-mesh-" + params.spec.template'';
  marker = "params.metadata.name + '/' + params.metadata.uid + '/' + params.status.approval.revision";
  searches = ''[request.namespace + ".svc.${dns.clusterDomain}", "svc.${dns.clusterDomain}", "${dns.clusterDomain}"]'';
  # The Pod's own name servers would lose the mesh's names, so validation
  # refuses them instead of replacing them here.
  ownResolver = ''(has(object.spec.dnsPolicy) && object.spec.dnsPolicy != "ClusterFirst") || (has(object.spec.dnsConfig) && has(object.spec.dnsConfig.nameservers) && object.spec.dnsConfig.nameservers.size() > 0)'';
  # Merged into the list by name, which keeps what the Pod already declares.
  containersWith = names': fields:
    lib.concatMapStringsSep ", " (kind: ''
      ${kind}: has(object.spec.${kind}) ? object.spec.${kind}.filter(c, c.name in ${names'}).map(c, Object.spec.${kind}{name: c.name, ${fields kind}}) : []'')
    lists;
  mount = name: path: kind: "volumeMounts: [Object.spec.${kind}.volumeMounts{name: ${name}, mountPath: ${path}, readOnly: true}]";
  apply = expression: {
    patchType = "ApplyConfiguration";
    applyConfiguration = {inherit expression;};
  };
  patch = expression: {
    patchType = "JSONPatch";
    jsonPatch = {inherit expression;};
  };
  csi = attributes: "csi: Object.spec.volumes.csi{driver: ${q names.driver}, readOnly: true, volumeAttributes: ${attributes}}";
  projected = ''params.spec.credentials.map(n, n).filter(n, n in params.status.approval.credentials && params.status.approval.credentials[n] == "Projection")'';
  # NET_RAW, also the runtime's default one, sends packets past the Pod's own
  # mesh firewall and reads those of its other containers.
  has' = path: field: lib.concatStringsSep " && " (lib.imap1 (n: _: "has(${lib.concatStringsSep "." ([path] ++ lib.take n field)})") field);
  lists' = field: values: path: "(${has' path ["securityContext" "capabilities" field]} && ${path}.securityContext.capabilities.${field}.exists(x, x.upperAscii() in ${q values}))";
  # containerd upper-cases each name and puts CAP_ before it. Dropping
  # CAP_NET_RAW so drops nothing.
  drops = lists' "drop" ["ALL" "NET_RAW"];
  adds = lists' "add" ["NET_RAW" "CAP_NET_RAW"];
  # Containers that a debugging request leaves alone.
  known = kind: name: ''(request.operation == "UPDATE" && (${q kind} != "ephemeralContainers" || (has(oldObject.spec.ephemeralContainers) && oldObject.spec.ephemeralContainers.exists(o, o.name == ${name}))))'';
  quiet = policy "MutatingAdmissionPolicy" "${names.volume}-capabilities" {
    paramKind = bindings;
    matchConstraints.resourceRules = [
      {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["pods"];
        operations = ["CREATE"];
        scope = "Namespaced";
      }
      {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["pods/ephemeralcontainers"];
        operations = ["UPDATE"];
        scope = "Namespaced";
      }
    ];
    matchConditions = [(matches "object.spec") live];
    reinvocationPolicy = "IfNeeded";
    # Validation decides about a container that asks for the capability.
    mutations = map (kind: let
      c = "object.spec.${kind}[i]";
      at = ''"/spec/${kind}/" + string(i) + "/securityContext'';
    in
      patch ''
        !has(object.spec.${kind}) ? [] : lists.range(object.spec.${kind}.size()).filter(i, !${known kind "${c}.name"} && !${drops c} && !${adds c}).map(i,
          !has(${c}.securityContext) ? JSONPatch{op: "add", path: ${at}", value: {"capabilities": {"drop": ["NET_RAW"]}}}
          : !has(${c}.securityContext.capabilities) ? JSONPatch{op: "add", path: ${at}/capabilities", value: {"drop": ["NET_RAW"]}}
          : !has(${c}.securityContext.capabilities.drop) ? JSONPatch{op: "add", path: ${at}/capabilities/drop", value: ["NET_RAW"]}
          : JSONPatch{op: "add", path: ${at}/capabilities/drop/-", value: "NET_RAW"})'')
    every;
  } (perNamespace "${names.volume}-capabilities" {});
  mutation = policy "MutatingAdmissionPolicy" names.volume {
    paramKind = bindings;
    matchConstraints = pods ["CREATE"] ["pods"];
    matchConditions = [
      (matches "object.spec")
      live
      {
        name = "approved";
        expression = approved;
      }
    ];
    # Everything below gives the same Pod when it runs again.
    reinvocationPolicy = "IfNeeded";
    variables = variables [
      {approval = "params.status.approval";}
      {projected = projected;}
    ];
    mutations =
      [
        (apply "Object{metadata: Object.metadata{annotations: {${q names.key}: ${marker}}, labels: {${q names.key}: params.metadata.uid}}}")
        # Worker maintenance previews the successor of a standalone Pod from
        # the Pod itself, which keeps the version of its creation.
        (patch ''
          !has(object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector", value: {${label}: variables.approval.templateGeneration}}]
          : !(${label} in object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector/" + jsonpatch.escapeKey(${label}), value: variables.approval.templateGeneration}]
          : (${preview}) && object.spec.nodeSelector[${label}] != variables.approval.templateGeneration ? [JSONPatch{op: "replace", path: "/spec/nodeSelector/" + jsonpatch.escapeKey(${label}), value: variables.approval.templateGeneration}]
          : []'')
        (patch ''
          !variables.approval.readinessGate || (has(object.spec.readinessGates) && object.spec.readinessGates.exists(g, g.conditionType == ${q names.key})) ? []
          : has(object.spec.readinessGates) ? [JSONPatch{op: "add", path: "/spec/readinessGates/-", value: {"conditionType": ${q names.key}}}]
          : [JSONPatch{op: "add", path: "/spec/readinessGates", value: [{"conditionType": ${q names.key}}]}]'')
        (patch ''
          variables.approval.dns != "Mesh" || ${ownResolver} ? [] : [
            JSONPatch{op: "add", path: "/spec/dnsConfig", value: {
              "nameservers": dyn([${q dns.address}]),
              "searches": dyn(${searches} + (has(object.spec.dnsConfig) && has(object.spec.dnsConfig.searches) ? object.spec.dnsConfig.searches.filter(s, !(s in ${searches})) : [])),
              "options": dyn((has(object.spec.dnsConfig) && has(object.spec.dnsConfig.options) ? object.spec.dnsConfig.options.map(o, has(o.value) ? {"name": o.name, "value": o.value} : {"name": o.name}) : [])
                  + (has(object.spec.dnsConfig) && has(object.spec.dnsConfig.options) && object.spec.dnsConfig.options.exists(o, o.name == "ndots") ? [] : [{"name": "ndots", "value": "5"}]))
            }},
            JSONPatch{op: "add", path: "/spec/dnsPolicy", value: "None"}
          ]'')
        (apply ''
          Object{spec: Object.spec{
            volumes: (params.spec.containers.exists(c, !(c in params.spec.trustContainers)) ? [Object.spec.volumes{name: ${q names.volume}, ${csi ''{"view": "mesh"}''}}] : [])
                + (params.spec.trustContainers.size() > 0 ? [Object.spec.volumes{name: ${q names.trustVolume}, ${csi ''{"view": "trust"}''}}] : [])
              + variables.projected.map(n, Object.spec.volumes{name: "${names.volume}-" + n, ${csi ''{"credential": n}''}}),
            ${containersWith "(params.spec.containers + params.spec.trustContainers)" (mount "(c.name in params.spec.trustContainers ? ${q names.trustVolume} : ${q names.volume})" (q names.view))}
          }}'')
        (apply ''
          Object{spec: Object.spec{${
            lib.concatMapStringsSep ", " (kind: ''
              ${kind}: has(object.spec.${kind}) ? object.spec.${kind}.filter(c, variables.projected.exists(n, c.name in params.spec.credentials[n].containers)).map(c, Object.spec.${kind}{
                name: c.name,
                volumeMounts: variables.projected.filter(n, c.name in params.spec.credentials[n].containers).map(n, Object.spec.${kind}.volumeMounts{name: "${names.volume}-" + n, mountPath: params.spec.credentials[n].mountPath, readOnly: true})
              }) : []'')
            lists
          }}}'')
        # As ordinary mesh workloads have it, unless the container sets its own.
        (apply ''
          Object{spec: Object.spec{${
            lib.concatMapStringsSep ", " (kind: ''
              ${kind}: has(object.spec.${kind}) ? object.spec.${kind}.filter(c, c.name in params.spec.trustContainers).map(c, Object.spec.${kind}{
                name: c.name,
                env: ${q names.trustVariables}.filter(e, !has(c.env) || !c.env.exists(v, v.name == e)).map(e, Object.spec.${kind}.env{name: e, value: ${q names.trustBundle}})
              }) : []'')
            lists
          }}}'')
        (apply ''
          Object{spec: Object.spec{
            containers: variables.approval.drainSeconds == 0 ? [] : object.spec.containers.filter(c, !has(c.lifecycle) || !has(c.lifecycle.preStop)).map(c, Object.spec.containers{
              name: c.name,
              lifecycle: Object.spec.containers.lifecycle{preStop: Object.spec.containers.lifecycle.preStop{sleep: Object.spec.containers.lifecycle.preStop.sleep{seconds: variables.approval.drainSeconds}}}
            })
          }}'')
      ]
      ++ lib.optional scheduleCapacity (apply ''
        Object{spec: Object.spec{containers: [Object.spec.containers{
          name: object.spec.containers[0].name,
          resources: Object.spec.containers.resources{limits: {${q names.key}: "1"}, requests: {${q names.key}: "1"}}
        }]}}'');
  } (perNamespace names.volume {});

  forbidden = lib.concatMap (name: [name "CAP_${name}"]) ["ALL" "BPF" "NET_ADMIN" "PERFMON" "SYS_ADMIN" "SYS_MODULE" "SYS_RAWIO"];
  isolation = spec: [
    {
      expression = "(!has(${spec}.hostNetwork) || !${spec}.hostNetwork) && (!has(${spec}.hostPID) || !${spec}.hostPID) && (!has(${spec}.hostIPC) || !${spec}.hostIPC)";
      message = "A Pod on the mesh cannot use the worker's network, process or IPC namespace";
    }
    {
      expression = each spec every "!has(c.securityContext) || ((!has(c.securityContext.privileged) || !c.securityContext.privileged) && (!has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || !c.securityContext.capabilities.add.exists(x, x.upperAscii() in ${q forbidden})))";
      message = "Containers on the mesh cannot be privileged or administer the network or kernel";
    }
    {
      expression = "!has(${spec}.volumes) || !${spec}.volumes.exists(v, has(v.hostPath))";
      message = "A Pod on the mesh cannot mount paths of its worker";
    }
  ];
  driven = spec: "${spec}.volumes.filter(v, has(v.csi) && v.csi.driver == ${q names.driver})";
  reservedMounts = spec: kinds: allowed: each spec kinds "!has(c.volumeMounts) || c.volumeMounts.all(m, !(m.name == ${q names.volume} || m.name.startsWith('${names.volume}-')) || (${allowed}))";
  writers = "!has(params.spec.writers) || ${user} in params.spec.writers.users || (has(request.userInfo.groups) && request.userInfo.groups.exists(g, g in params.spec.writers.groups))";
  trusted = "${user} in ${q workloadControllers} || ${user} in params.spec.controllers";
  preview = "has(request.dryRun) && request.dryRun && ${user} in ${q maintenance}";
  validation = policy "ValidatingAdmissionPolicy" names.volume {
    paramKind = bindings;
    matchConstraints = pods ["CREATE" "UPDATE"] ["pods" "pods/ephemeralcontainers"];
    matchConditions = [
      {
        name = "account";
        # The scheduler, controllers and kubelets update Pods often.
        expression = ''params.spec.namespace == request.namespace && params.spec.serviceAccountName == ${account "object.spec"} && (request.operation == "CREATE" || object.spec != oldObject.spec)'';
      }
      live
    ];
    variables = variables [
      {creating = ''request.operation == "CREATE"'';}
      {approved = approved;}
      {projected = "variables.approved ? ${projected} : []";}
    ];
    validations =
      [
        {
          expression = "!variables.creating || variables.approved";
          messageExpression = ''"The mesh binding " + params.metadata.name + " is not approved yet"'';
          message = "The mesh binding of this ServiceAccount is not approved yet";
        }
        {
          expression = "!variables.creating || !variables.approved || ${entry "object.metadata" "annotations" (q names.key)} == ${marker}";
          message = "The Pod lacks the mark of its mesh binding. Omit the annotation ${names.key} and retry";
        }
        {
          expression = "!variables.creating || !variables.approved || ${entry "object.spec" "nodeSelector" label} == params.status.approval.templateGeneration";
          message = "Leave the node label of the mesh template to admission";
        }
        {
          expression = "!variables.creating || !has(object.spec.nodeName) || object.spec.nodeName == ''";
          message = "The scheduler must place a Pod on the mesh";
        }
        {
          expression = ''!variables.creating || !variables.approved || params.status.approval.dns != "Mesh" || (has(object.spec.dnsConfig) && has(object.spec.dnsConfig.nameservers) && object.spec.dnsConfig.nameservers == [${q dns.address}])'';
          message = "Custom name servers hide the mesh's names. Omit dnsPolicy and dnsConfig.nameservers, or set dns = false in the template";
        }
        {
          expression = ''
            !variables.creating || !has(object.spec.volumes) || object.spec.volumes.all(v,
              (has(v.csi) && v.csi.driver == ${q names.driver}) == (v.name == ${q names.volume} || v.name.startsWith("${names.volume}-"))
            ) && ${driven "object.spec"}.all(v, has(v.csi.readOnly) && v.csi.readOnly && has(v.csi.volumeAttributes) && (
              v.name == ${q names.volume} ? v.csi.volumeAttributes == {"view": "mesh"}
                : v.name == ${q names.trustVolume} ? v.csi.volumeAttributes == {"view": "trust"}
              : variables.projected.exists(n, v.name == "${names.volume}-" + n && v.csi.volumeAttributes == {"credential": n})
            ))'';
          message = "Volumes named ${names.volume} or of the driver ${names.driver} come from the binding alone";
        }
        {
          # The controller withdraws an approval while it checks a change. A
          # debug container must not gain from that.
          expression = reservedMounts "object.spec" every ''
            has(m.readOnly) && m.readOnly && !has(m.subPath) && !has(m.subPathExpr) && (
              m.name == ${q names.volume} ? c.name in params.spec.containers
                : m.name == ${q names.trustVolume} ? c.name in params.spec.trustContainers
              : params.spec.credentials.exists(n, m.name == "${names.volume}-" + n && c.name in params.spec.credentials[n].containers))'';
          message = "Only the containers that the binding names can mount the mesh view and its credentials";
        }
        {
          # RBAC alone decides who may debug a Pod.
          expression = ''(has(request.subResource) && request.subResource == "ephemeralcontainers") || ${writers} || ${trusted} || (${preview})'';
          message = "Only the binding's writers can deploy with this ServiceAccount";
        }
        {
          expression = lib.concatMapStringsSep " && " (kind: "(!has(object.spec.${kind}) || object.spec.${kind}.all(c, ${known kind "c.name"} || (${drops "c"} && !${adds "c"}) || (${adds "c"} && c.name in params.spec.rawNetworkContainers)))") every;
          message = "Containers on the mesh drop NET_RAW. The cluster declaration can allow it to a named container";
        }
      ]
      ++ isolation "object.spec";
  } (perNamespace names.volume deny);

  # Pods outside any binding, for which no parameter exists. Whatever the
  # drain of a worker trusts as a projection of the mesh carries the label,
  # and the registry knows every label that a binding gives.
  marked = object: "(${entry "${object}.metadata" "annotations" (q names.key)} + ' ' + ${entry "${object}.metadata" "labels" (q names.key)})";
  marks =
    validating "${names.volume}-marks" {
      matchConstraints = pods ["CREATE" "UPDATE"] ["pods"];
      validations = [
        {
          expression = ''request.operation == "CREATE" || ${marked "object"} == ${marked "oldObject"}'';
          message = "A Pod keeps the mark of its mesh binding";
        }
        {
          expression = ''request.operation != "CREATE" || (has(object.metadata.labels) && ${q names.key} in object.metadata.labels) || (${entry "object.metadata" "annotations" (q names.key)} == "" && (!has(object.spec.volumes) || ${driven "object.spec"}.size() == 0))'';
          message = "Only a mesh binding gives a Pod the annotation ${names.key} and volumes of the driver ${names.driver}";
        }
      ];
    } {}
    ++ validating "${names.volume}-registry" {
      paramKind = {
        apiVersion = names.apiVersion;
        kind = "PodMeshRegistry";
      };
      matchConstraints =
        pods ["CREATE"] ["pods"]
        // {
          objectSelector.matchExpressions = [
            {
              inherit (names) key;
              operator = "Exists";
            }
          ];
        };
      variables = variables [{name = ''request.namespace + "." + ${account "object.spec"}'';}];
      validations = [
        {
          expression = "has(params.bindings) && variables.name in params.bindings && ${marked "object"} == variables.name + '/' + params.bindings[variables.name] + ' ' + params.bindings[variables.name].split('/')[0]";
          message = "The mark ${names.key} does not belong to an approved mesh binding of this ServiceAccount";
        }
      ];
    } {
      paramRef = {
        name = names.registry;
        parameterNotFoundAction = "Deny";
      };
    };

  template = object: "(request.kind.kind == 'CronJob' ? ${object}.spec.jobTemplate.spec.template : ${object}.spec.template)";
  workloads = policy "ValidatingAdmissionPolicy" "${names.volume}-workloads" {
    paramKind = bindings;
    matchConstraints.resourceRules = map (rule:
      rule
      // {
        operations = ["CREATE" "UPDATE"];
        scope = "Namespaced";
      }) [
      {
        apiGroups = ["apps"];
        apiVersions = ["v1"];
        resources = ["deployments" "replicasets" "statefulsets" "daemonsets"];
      }
      {
        apiGroups = ["batch"];
        apiVersions = ["v1"];
        resources = ["jobs" "cronjobs"];
      }
      {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["replicationcontrollers"];
      }
    ];
    matchConditions = [
      {
        name = "account";
        expression = "has(${template "object"}.spec) && params.spec.namespace == request.namespace && params.spec.serviceAccountName == ${account "${template "object"}.spec"}";
      }
      {
        # Scaling, pausing and status are no change of what runs.
        name = "changed";
        expression = ''request.operation == "CREATE" || ${template "object"} != ${template "oldObject"}'';
      }
      live
    ];
    variables = variables [{pod = "${template "object"}.spec";}];
    validations =
      [
        {
          expression = "${writers} || ${trusted} || (request.operation == 'UPDATE' && ${user} in ${q maintenance} && ${template "object"}.spec == ${template "oldObject"}.spec)";
          message = "Only the binding's writers can deploy with this ServiceAccount";
        }
        {
          expression = "!has(variables.pod.nodeName) || variables.pod.nodeName == ''";
          message = "The scheduler must place a Pod on the mesh";
        }
        {
          expression = "!has(variables.pod.volumes) || variables.pod.volumes.all(v, !(has(v.csi) && v.csi.driver == ${q names.driver}) && v.name != ${q names.volume} && !v.name.startsWith('${names.volume}-'))";
          message = "Omit the volumes of the mesh. Admission adds them to each Pod";
        }
        {
          expression = each "variables.pod" lists "!${adds "c"} || c.name in params.spec.rawNetworkContainers";
          message = "Containers on the mesh drop NET_RAW. The cluster declaration can allow it to a named container";
        }
      ]
      ++ isolation "variables.pod";
  } (perNamespace "${names.volume}-workloads" deny);

  mark = object: key: entry "${object}.metadata" "annotations" (q key);
  # Declared bindings belong to bootstrap. Others need the right to bind a
  # ServiceAccount of the target namespace, apart from creating the
  # cluster-scoped object.
  labels =
    policy "MutatingAdmissionPolicy" "${names.volume}-bindings" {
      matchConstraints.resourceRules = [
        {
          apiGroups = [names.group];
          apiVersions = ["v1"];
          resources = ["podmeshbindings"];
          operations = ["CREATE" "UPDATE"];
          scope = "Cluster";
        }
      ];
      reinvocationPolicy = "IfNeeded";
      mutations = [(apply "Object{metadata: Object.metadata{labels: {${q names.namespace}: object.spec.namespace}}}")];
    } [
      {
        name = "${names.volume}-bindings";
        spec.policyName = "${names.volume}-bindings";
      }
    ];
  objects = digest:
    validating "${names.volume}-bindings" {
      matchConstraints.resourceRules = [
        {
          apiGroups = [names.group];
          apiVersions = ["v1"];
          resources = ["podmeshbindings"];
          operations = ["CREATE" "UPDATE" "DELETE"];
          scope = "Cluster";
        }
      ];
      variables = variables [
        {subject = ''request.operation == "DELETE" ? oldObject : object'';}
        {before = ''request.operation == "CREATE" ? "" : ${mark "oldObject" names.declaration}'';}
        {after = ''request.operation == "DELETE" ? "" : ${mark "object" names.declaration}'';}
        {settled = ''request.operation == "UPDATE" && object.spec == oldObject.spec && variables.before == variables.after'';}
      ];
      validations = [
        {
          expression = ''request.operation == "DELETE" || (has(object.metadata.labels) && ${q names.namespace} in object.metadata.labels && object.metadata.labels[${q names.namespace}] == object.spec.namespace)'';
          message = "The label ${names.namespace} of a binding is its namespace";
        }
        {
          expression = ''${user} == ${q installer} || (${user} == ${q controller} && variables.settled) || (variables.before == "" && variables.after == "")'';
          message = "Change this binding through the cluster declaration";
        }
        {
          expression = ''request.operation == "DELETE" || variables.after != "" || !has(object.spec.rawNetworkContainers) || object.spec.rawNetworkContainers.size() == 0'';
          message = "Only the cluster declaration can allow NET_RAW";
        }
        {
          expression = ''${user} in ${q [installer controller]} || authorizer.group(${q names.group}).resource("podmeshbindings").namespace(variables.subject.spec.namespace).check("bind").allowed()'';
          message = "Creating, changing or deleting a binding needs the verb bind on podmeshbindings in its target namespace";
        }
        {
          expression = ''${user} == ${q controller} || request.operation != "UPDATE" || (${mark "object" names.retry} == ${mark "oldObject" names.retry} && (has(oldObject.metadata.finalizers) && ${q names.finalizer} in oldObject.metadata.finalizers) == (has(object.metadata.finalizers) && ${q names.finalizer} in object.metadata.finalizers))'';
          message = "Leave the finalizer and retry annotation to the binding controller";
        }
        {
          # The API servers read policies in the order of their changes, and
          # this one comes last. Its answer shows the controller that the
          # others are in effect, before it approves a binding.
          expression = ''!(has(request.dryRun) && request.dryRun && ${user} == ${q controller} && request.operation == "UPDATE" && ${mark "object" names.probe} != "")'';
          message = "${names.probe}:${digest}";
        }
      ];
    } {};
  # The binding controller may cancel obsolete requests. The requester check
  # of worker maintenance applies only when creating one.
  replacements = validating "${names.volume}-replacements" {
    matchConstraints.resourceRules = [
      {
        apiGroups = [names.group];
        apiVersions = ["v1"];
        resources = ["podreplacements"];
        operations = ["CREATE" "DELETE"];
        scope = "Namespaced";
      }
    ];
    matchConditions = [
      {
        name = "controller";
        expression = "${user} == ${q controller}";
      }
    ];
    validations = [
      {
        expression = ''(request.operation == "DELETE" ? oldObject : object).spec.requester == "pod-mesh"'';
        message = "The Pod mesh controller can create and cancel only its own replacement requests";
      }
    ];
  } {};
  others = mutation ++ labels ++ quiet ++ validation ++ marks ++ workloads ++ replacements;
  digest = builtins.substring 0 32 (builtins.hashString "sha256" (builtins.toJSON (others ++ objects "")));
in {
  inherit digest;
  resources = others ++ objects digest;
}
