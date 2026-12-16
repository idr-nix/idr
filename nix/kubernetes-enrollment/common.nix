{
  top,
  lib,
  cfg,
  systemdPackage,
}: let
  inherit (lib) mkOption types;
  k = top.idr-lib.kubernetes;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  group = "rbac.authorization.k8s.io";
  name = types.addCheck (types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?") (n: builtins.stringLength n <= 63);
  grant = namespace: role: rules: let
    metadata = {name = role;} // lib.optionalAttrs (namespace != null) {inherit namespace;};
    kind =
      if namespace == null
      then "ClusterRole"
      else "Role";
    resource = {
      apiVersion = "${group}/v1";
      inherit metadata;
    };
  in [
    (resource // {inherit kind rules;})
    (resource
      // {
        kind = "${kind}Binding";
        roleRef = {
          inherit kind;
          apiGroup = group;
          name = role;
        };
        subjects = [
          {
            kind = "User";
            name = cfg.username;
            apiGroup = group;
          }
        ];
      })
  ];
in {
  inherit pkgs grant group name;
  program = lib.getExe top.self.packages.${system}.idr-kubernetes-enrollment;
  secrets = k.apiSecrets cfg.api;
  settings = {
    inherit (cfg) cluster namespace configMap;
    kubeconfig = toString (k.kubeconfigFile pkgs cfg.api);
  };
  options = {
    cluster = mkOption {
      # Even if every byte needs JSON escaping, the identifier and all
      # other enrollment fields must fit the 4 KiB request limit.
      type = types.addCheck types.nonEmptyStr (s: builtins.stringLength s <= 512);
      description = "Stable identity of this Kubernetes cluster, up to 512 bytes.";
    };
    namespace = mkOption {
      type = name;
      default = "idr-enrollment";
      description = "Namespace for the worker registry.";
    };
    configMap = mkOption {
      type = name;
      default = "workers";
      description = "Immutable registry header name and prefix of the worker and claim ConfigMaps.";
    };
    api = mkOption {
      type = k.types.api;
      description = "Kubernetes API connection with a dedicated identity.";
    };
    username = mkOption {
      type = types.addCheck types.nonEmptyStr (user: !lib.hasPrefix "system:" user);
      description = "Dedicated API client username for the generated grants.";
    };
    resources = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      description = "Bootstrap resources for the cluster's privileged resource writer.";
    };
  };
  ledger = verbs: {
    apiGroups = [""];
    resources = ["configmaps"];
    inherit verbs;
  };
}
