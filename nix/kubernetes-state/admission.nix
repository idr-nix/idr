{
  lib,
  owner,
  namespace,
  scope,
  publisher,
  limitedWriters,
}: let
  # Kubernetes itself also writes here. Its controllers replace the Pods of a
  # failed worker, for example, and an eviction makes the API server update
  # the Pod's disruption budget. Who controls these components controls the
  # cluster, so refusing them would protect nothing.
  system = {
    users = ["system:apiserver" "system:kube-controller-manager" "system:kube-scheduler"];
    groups = ["system:nodes" "system:serviceaccounts:kube-system"];
  };
  writers = lib.unique ([publisher] ++ system.users ++ scope.writers ++ lib.attrNames scope.controllers);
  acting = "request.userInfo.username == ${builtins.toJSON publisher}";
  name = "idr-state-${owner}.${namespace}";
  apiVersion = "admissionregistration.k8s.io/v1";
  selector.matchLabels."kubernetes.io/metadata.name" = namespace;
  operations = ["CREATE" "UPDATE" "DELETE"];
  among = users: groups:
    "request.userInfo.username in ${builtins.toJSON users}"
    + lib.optionalString (groups != []) " || request.userInfo.groups.exists(g, g in ${builtins.toJSON groups})";
  # A request for the object itself has no subResource field.
  resource = ''(request.resource.resource + (has(request.subResource) ? "/" + request.subResource : ""))'';
  limited = w: " || ((${among w.users w.groups}) && request.operation in ${builtins.toJSON w.operations} && request.resource.group == ${builtins.toJSON w.apiGroup} && ${resource} in ${builtins.toJSON w.resources})";
  approved = among writers (lib.unique (system.groups ++ scope.groups)) + lib.concatMapStrings limited limitedWriters;
  # The publisher cannot request a token for another service account by
  # writing an annotated Secret, even with ordinary Secret write access.
  tokenGuard = ''request.userInfo.username != ${builtins.toJSON publisher} || request.operation == "DELETE" || request.resource.group != "" || request.resource.resource != "secrets" || !has(object.type) || object.type != "kubernetes.io/service-account-token"'';
  constraints = {
    namespaceSelector = selector;
    # Events change no workload. Controllers that are not admitted here,
    # such as a storage provisioner, report through them on these objects.
    excludeResourceRules = [
      {
        inherit operations;
        apiGroups = ["" "events.k8s.io"];
        apiVersions = ["*"];
        resources = ["events"];
        scope = "Namespaced";
      }
    ];
    resourceRules = [
      {
        inherit operations;
        apiGroups = ["*"];
        apiVersions = ["*"];
        resources = ["*/*"];
        scope = "Namespaced";
      }
      {
        inherit operations;
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["namespaces" "namespaces/*"];
        scope = "Cluster";
      }
    ];
  };
  # A denied dry run observes admission on the serving API replica, including
  # the exact actor list. No probe object is ever persisted.
  probe = "idr-state-${builtins.hashString "sha256" (builtins.toJSON {inherit owner namespace constraints approved tokenGuard acting;})}";
  policy = {
    inherit apiVersion;
    kind = "ValidatingAdmissionPolicy";
    metadata = {inherit name;};
    spec = {
      failurePolicy = "Fail";
      matchConstraints = constraints;
      validations =
        [
          {
            expression = tokenGuard;
            message = "The publisher cannot issue service account tokens";
          }
          {
            expression = approved;
            message = "Only declared writers can change this namespace";
          }
          {
            expression = ''!(request.dryRun == true && request.operation == "CREATE" && request.resource.group == "" && request.resource.resource == "configmaps" && object.metadata.name == "idr-state-probe" && ${acting})'';
            message = probe;
          }
        ]
        ++ lib.optional (namespace == "default") {
          expression = ''!(${acting} && request.resource.group == "" && request.resource.resource == "services" && request.name == "kubernetes")'';
          message = "The publisher must preserve the Kubernetes API Service";
        };
    };
  };
  binding = {
    inherit apiVersion;
    kind = "ValidatingAdmissionPolicyBinding";
    metadata = {inherit name;};
    spec = {
      policyName = name;
      validationActions = ["Deny"];
      matchResources.namespaceSelector = selector;
    };
  };
in {
  inherit probe;
  resources = [policy binding];
}
