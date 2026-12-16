{
  lib,
  username,
  namespaces,
}: let
  apiVersion = "admissionregistration.k8s.io/v1";
  name = "idr-worker-migration";
  key = "idr.io/migration-lock";
  actor = "request.userInfo.username == ${builtins.toJSON username}";
  ticket = obj: ''(${obj} != null && has(${obj}.metadata.annotations) && "${key}" in ${obj}.metadata.annotations ? ${obj}.metadata.annotations["${key}"] : "")'';
  same = field: "(has(oldObject.${field}) == has(object.${field}) && (!has(object.${field}) || object.${field} == oldObject.${field}))";
  unchanged = a: b: ''(!has(${a}.metadata.annotations) || ${a}.metadata.annotations.all(k, k == "${key}" || (has(${b}.metadata.annotations) && k in ${b}.metadata.annotations && ${a}.metadata.annotations[k] == ${b}.metadata.annotations[k])))'';
  vars = {
    mine = actor;
    migration = ''request.resource.resource == "virtualmachineinstancemigrations"'';
    before = ticket "oldObject";
    after = ticket "object";
  };
  rules = [
    {
      expression = ''variables.mine || variables.before == variables.after || request.operation == "DELETE"'';
      message = "Only the drain controller can change a migration ticket";
    }
    {
      # KubeVirt deletes an instance that has ended to start its guest again.
      expression = ''variables.migration || variables.before == "" || (request.operation == "UPDATE" && object.spec == oldObject.spec) || (request.operation == "DELETE" && request.resource.resource == "virtualmachineinstances" && has(oldObject.status) && has(oldObject.status.phase) && oldObject.status.phase in ["Succeeded", "Failed"])'';
      message = "This VM or instance is locked for live migration";
    }
    {
      expression = ''!variables.mine || variables.migration || (request.operation == "UPDATE" && object.spec == oldObject.spec && ${same "metadata.labels"} && ${same "metadata.ownerReferences"} && ${same "metadata.finalizers"} && ${unchanged "object" "oldObject"} && ${unchanged "oldObject" "object"})'';
      message = "Maintenance can change only the migration ticket";
    }
    {
      expression = ''!variables.migration || request.operation != "CREATE" || (variables.mine ? (variables.after != "" && object.metadata.name == variables.after && !has(object.spec.sendTo) && !has(object.spec.receive)) : (!has(object.metadata.name) || !object.metadata.name.startsWith("idr-drain-")))'';
      message = "Reserved migration name or missing ticket";
    }
  ];
  matchConstraints = {
    namespaceSelector.matchExpressions = [
      {
        key = "kubernetes.io/metadata.name";
        operator = "In";
        values = namespaces;
      }
    ];
    resourceRules = [
      {
        apiGroups = ["kubevirt.io"];
        apiVersions = ["*"];
        resources = ["virtualmachines" "virtualmachineinstances" "virtualmachineinstancemigrations"];
        operations = ["CREATE" "UPDATE" "DELETE"];
        scope = "Namespaced";
      }
    ];
  };
  probe = "idr-worker-probe-${builtins.hashString "sha256" (builtins.toJSON {inherit vars rules matchConstraints;})}";
in {
  inherit probe;
  resources = lib.optionals (namespaces != []) [
    {
      inherit apiVersion;
      kind = "ValidatingAdmissionPolicy";
      metadata = {inherit name;};
      spec = {
        inherit matchConstraints;
        failurePolicy = "Fail";
        variables = lib.mapAttrsToList (name: expression: {inherit name expression;}) vars;
        validations =
          rules
          ++ [
            {
              expression = ''!(request.dryRun == true && variables.mine && variables.after == "probe")'';
              message = probe;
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
}
