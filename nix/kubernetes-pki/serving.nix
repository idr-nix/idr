{
  lib,
  idr-lib,
}: let
  defaultRole = "idr:kubelet-serving-approver";
  roleNameType = lib.types.addCheck lib.types.nonEmptyStr (
    name: !lib.elem name ["." ".."] && builtins.match "[^/%]+" name != null
  );
  rbac = "rbac.authorization.k8s.io";
  apiVersion = "${rbac}/v1";
  isIP = name: idr-lib.isIPv4 name || idr-lib.isIPv6 name;
  label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?";
  namespace = name: builtins.stringLength name <= 63 && builtins.match label name != null;
  policy = {
    cluster,
    namespace,
    configMap,
    bootstrapNamespace,
  }: {
    inherit cluster namespace configMap bootstrapNamespace;
  };
  inventory = nodes: enrollment: let
    records =
      lib.mapAttrs (name: node: {
        nodeIPs = lib.sort builtins.lessThan node.nodeIPs;
        dnsNames = lib.sort builtins.lessThan (
          if (node.dnsNames or null) == null
          then lib.optional (!isIP name) name
          else node.dnsNames
        );
      })
      nodes;
    authority =
      if enrollment == null
      then null
      else policy enrollment;
  in
    assert lib.assertMsg (authority
      == null
      || (
        lib.types.nonEmptyStr.check authority.cluster
        && namespace authority.namespace
        && namespace authority.bootstrapNamespace
        && authority.namespace != authority.bootstrapNamespace
        # Leave space for .node. and a 63-byte canonical worker name.
        && builtins.stringLength authority.configMap <= 184
        && builtins.match "${label}(\\.${label})*" authority.configMap != null
      )) "Kubernetes enrollment needs a cluster, a ConfigMap name of at most 184 bytes and distinct registry and bootstrap namespaces."; {
      nodes = records;
      enrollment = authority;
    };
  digest = inv: builtins.hashString "sha256" (builtins.toJSON inv);
in {
  inherit inventory roleNameType;
  roleName = defaultRole;
  resources = {
    nodes ? {},
    users,
    roleName ? defaultRole,
    enrollment ? null,
  }: let
    csr = resources: verbs: {
      inherit resources verbs;
      apiGroups = ["certificates.k8s.io"];
    };
    subjects = map (name: {
      kind = "User";
      apiGroup = rbac;
      inherit name;
    }) (lib.unique users);
    grant = kind: extra: rules: let
      metadata = {name = roleName;} // extra;
    in [
      {inherit apiVersion kind metadata rules;}
      {
        inherit apiVersion subjects;
        kind = "${kind}Binding";
        metadata = removeAttrs metadata ["annotations"];
        roleRef = {
          apiGroup = rbac;
          inherit kind;
          name = roleName;
        };
      }
    ];
    inv = inventory nodes enrollment;
    permitted = user:
      user
      != ""
      && user != "system:anonymous"
      && !lib.hasPrefix "system:node:" user
      && (enrollment == null || !lib.hasPrefix "system:serviceaccount:${enrollment.bootstrapNamespace}:" user);
  in
    assert lib.assertMsg (roleNameType.check roleName) "Serving approver roleName must be a nonempty Kubernetes path segment other than . or .. and contain neither / nor %.";
    assert lib.assertMsg (lib.all permitted users) "Approval requires dedicated users, separate from workers, bootstrap accounts and anonymous callers.";
      grant "ClusterRole" {annotations.idr-inventory-sha256 = digest inv;} ([
          (csr ["certificatesigningrequests"] ["list" "watch"])
          (csr ["certificatesigningrequests/approval"] ["update"])
          ((csr ["signers"] ["approve"])
            // {
              resourceNames = ["kubernetes.io/kubelet-serving"] ++ lib.optional (enrollment != null) "kubernetes.io/kube-apiserver-client-kubelet";
            })
          {
            apiGroups = [rbac];
            resources = ["clusterroles"];
            resourceNames = [roleName];
            verbs = ["get"];
          }
        ]
        ++ lib.optional (enrollment != null) {
          apiGroups = [""];
          resources = ["nodes"];
          verbs = ["get"];
        })
      ++ lib.optionals (enrollment != null) (grant "Role" {inherit (enrollment) namespace;} [
        {
          apiGroups = [""];
          resources = ["configmaps"];
          verbs = ["get"];
        }
      ]);
}
