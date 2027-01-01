# The cluster's KubeVirt, declared on the service that bootstraps the cluster.
# The module gives bootstrap its waves and offers the other services what
# they need to know of it.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.kubevirt-cluster;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  own = import ./. pkgs {inherit (cfg) spec guests;};
in {
  _class = "service";
  key = toString ./cluster-module.nix;
  options.idr.kubevirt-cluster = {
    spec = mkOption {
      type = types.attrsOf (pkgs.formats.json {}).type;
      default = {};
      example = {configuration.developerConfiguration.featureGates = ["HostDevices"];};
      description = "Fields of [the KubeVirt resource's `spec`](https://kubevirt.io/api-reference/).";
    };
    guests = mkOption {
      type = types.attrsOf (types.submodule {
        options.hotplug = mkOption {
          type = types.bool;
          default = false;
          description = "Whether guests can attach file system volumes while they run.";
        };
      });
      default = {};
      example = {guests.hotplug = true;};
      description = "Namespaces where virtual machines can run. Their launchers share the worker's user namespace there.";
    };
    capabilities = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      description = "What workers with `kubevirt-worker` prove, for the drain controller's `capabilities`.";
    };
    managedInfrastructure = mkOption {
      type = types.raw;
      readOnly = true;
      description = "KubeVirt's handler, for the drain controller's `managedInfrastructure`.";
    };
    state = mkOption {
      type = types.raw;
      readOnly = true;
      description = "Module for a declaration of Kubernetes state. It declares the namespaces of `guests`, which the drain controller's `kubevirtNamespaces` lists, and admits KubeVirt's service accounts there.";
    };
    infrastructure = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      internal = true;
      description = "Bootstrap waves of KubeVirt, which the module puts after the add-ons and ahead of the service's other infrastructure.";
    };
  };
  config.idr = {
    kubevirt-cluster = {inherit (own) capabilities managedInfrastructure state infrastructure;};
    # Behind the add-ons, and ahead of what protects KubeVirt's objects, such
    # as the drain controller's infrastructure.
    kubernetes-bootstrap.infrastructure = lib.mkOrder 750 cfg.infrastructure;
  };
}
