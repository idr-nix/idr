# What other components and the operator contribute to the check's cluster.
{lib}: let
  rbac = "rbac.authorization.k8s.io";
  meta = name: namespace: {inherit name;} // lib.optionalAttrs (namespace != null) {inherit namespace;};
  allow = user: namespace: rules: let
    kind =
      if namespace == null
      then "ClusterRole"
      else "Role";
  in [
    {
      apiVersion = "${rbac}/v1";
      inherit kind;
      metadata = meta "check-${user}" namespace;
      rules =
        map (r: {
          apiGroups = [(lib.elemAt r 0)];
          resources = lib.elemAt r 1;
          verbs = lib.elemAt r 2;
        })
        rules;
    }
    {
      apiVersion = "${rbac}/v1";
      kind = "${kind}Binding";
      metadata = meta "check-${user}" namespace;
      roleRef = {
        apiGroup = rbac;
        inherit kind;
        name = "check-${user}";
      };
      subjects = [
        {
          apiGroup = rbac;
          kind = "User";
          name = user;
        }
      ];
    }
  ];
  developer = [
    ["" ["pods" "pods/ephemeralcontainers"] ["*"]]
    ["apps" ["deployments"] ["*"]]
    ["batch" ["jobs"] ["*"]]
  ];
in
  map (name: {
    apiVersion = "v1";
    kind = "Namespace";
    metadata = {inherit name;};
  }) ["calls" "lab" "stray"]
  # The definition does not depend on the configuration.
  ++ lib.filter (r: r.kind == "CustomResourceDefinition")
  (import ../../../kubernetes-bootstrap/isolation.nix {
    inherit lib;
    cfg = {};
  }).resources
  ++ lib.concatMap (account:
    map (namespace: {
      apiVersion = "v1";
      kind = "ServiceAccount";
      metadata = {
        name = account;
        inherit namespace;
      };
    }) ["calls" "lab"]) ["voice" "tool"]
  ++ allow "publisher" "calls" developer
  ++ allow "other" "calls" developer
  ++ allow "blue:drain" "calls" [
    ["" ["pods"] ["create"]]
    ["" ["pods/eviction"] ["create"]]
  ]
  ++ lib.concatMap (user: allow user null [["idr.io" ["podmeshbindings"] ["get" "create" "patch" "delete"]]]) ["lab" "other"]
  ++ lib.concatMap (namespace: allow "lab" namespace [["idr.io" ["podmeshbindings"] ["bind"]]]) ["lab" "stray"]
