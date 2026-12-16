# Raw block volumes need a worker that runs in the host's user namespace and
# has proven the RBD helper. Kubelet does not check node selectors again, so
# a debug container cannot bring a device to a Pod that was placed without.
{
  lib,
  bound,
  validating,
  rule,
  variables,
}: let
  json = builtins.toJSON;
  prefix = "idr.io.node-restriction.kubernetes.io/";
  isolation = json "${prefix}isolation";
  rbd = json "${prefix}raw-rbd";
  devices = field: "(has(object.spec.${field}) && object.spec.${field}.exists(c, has(c.volumeDevices) && size(c.volumeDevices) > 0))";
  selects = label: value: "(has(object.spec.nodeSelector) && ${label} in object.spec.nodeSelector && object.spec.nodeSelector[${label}] == ${json value})";
  # Admission sees a claim's name, not its driver. The administrator vouches
  # for accounts that use other drivers, which then only need a host worker.
  account = ''(has(object.spec.serviceAccountName) && object.spec.serviceAccountName != "" ? object.spec.serviceAccountName : "default")'';
  other = ''("devices." + request.namespace) in params.data && (params.data["devices." + request.namespace] == "*" || ${account} in params.data["devices." + request.namespace].split(","))'';
  active = ''params.data.phase == "enforced"'';
  create.resourceRules = [((rule [""] ["pods"] ["CREATE"]) // {apiVersions = ["v1"];})];
  add = label: value: ''
    !variables.needed ? [] : !has(object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector", value: {${label}: ${json value}}}] : !(${label} in object.spec.nodeSelector) ? [JSONPatch{op: "add", path: "/spec/nodeSelector/" + jsonpatch.escapeKey(${label}), value: ${json value}}] : []'';
  needs = fields:
    variables {
      needed = "${active} && (${lib.concatMapStringsSep " || " devices fields})";
      other = other;
    };
  # A patch sees the earlier ones, so the second finds the selector.
  patch = expression: {
    patchType = "JSONPatch";
    jsonPatch = {inherit expression;};
  };
  placed = {
    expression = ''!variables.needed || (${selects isolation "host"} && (variables.other || ${selects rbd "v1"}))'';
    message = "Raw block volumes need a worker with host isolation and raw RBD support. This Pod is not placed on one.";
  };
in
  bound "MutatingAdmissionPolicy" "idr-raw-block" true {
    matchConstraints = create;
    reinvocationPolicy = "IfNeeded";
    variables = needs ["containers" "initContainers"];
    mutations = [
      (patch (add isolation "host"))
      (patch (lib.replaceStrings ["!variables.needed ?"] ["!variables.needed || variables.other ?"] (add rbd "v1")))
    ];
  }
  ++ validating "idr-raw-block" true {
    matchConstraints = create;
    variables = needs ["containers" "initContainers"];
    validations = [placed];
  }
  ++ validating "idr-raw-block-debug" true {
    matchConstraints.resourceRules = [((rule [""] ["pods/ephemeralcontainers"] ["UPDATE"]) // {apiVersions = ["v1"];})];
    variables = needs ["ephemeralContainers"];
    validations = [placed];
  }
