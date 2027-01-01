# The Cilium operator, CoreDNS and the workers' DNS cache, declared on the
# service that bootstraps the cluster. The module gives bootstrap its waves
# and offers the other services their parts.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.kubernetes-addons;
  build = import ./. top.idr-lib;
  packagesOf = package: top.inputs.nixpkgs.legacyPackages.${package.stdenv.hostPlatform.system};
  pkgs = packagesOf systemdPackage;
  declaration = {
    inherit (cfg) namespace clusterDomain dnsIPs localDNSIPs retireLocalDNS upstreams agentNamespace agentUsers patches;
  };
  own = build pkgs declaration;
in {
  _class = "service";
  key = toString ./service-module.nix;
  options.idr.kubernetes-addons = {
    namespace = mkOption {
      type = types.nonEmptyStr;
      default = "idr-addons";
      description = "Namespace of the add-ons, for them alone.";
    };
    clusterDomain = mkOption {
      type = types.nonEmptyStr;
      default = "cluster.local";
      description = "DNS domain of the cluster.";
    };
    dnsIPs = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = ["10.96.0.10"];
      example = ["10.96.0.10" "fd44::a"];
      description = "Addresses of CoreDNS: a free one from each of the cluster's Service ranges, with the primary IP family first. Kubernetes never changes the address of a Service.";
    };
    localDNSIPs = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = ["10.96.0.11"];
      example = ["10.96.0.11" "fd44::b"];
      description = "Addresses of the DNS cache that runs on each worker, with the same IP families as `dnsIPs`. Without any, Pods ask CoreDNS directly.";
    };
    retireLocalDNS = mkOption {
      type = types.bool;
      default = false;
      description = "Remove the DNS cache. CoreDNS then answers at the cache's addresses too, for the Pods that started with them.";
    };
    upstreams = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "IP addresses of at most 15 resolvers for names outside the cluster, which the Pod network has to reach. Without any, CoreDNS answers only for the cluster.";
    };
    agentNamespace = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = "idr-node-agents";
      description = "The registrar's `agentNamespace`, which holds the accounts of the Cilium agents on enrolled workers. Null without a registrar.";
    };
    agentUsers = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "API usernames in the certificates of the Cilium agents on workers with preissued credentials.";
    };
    patches = mkOption {
      type = types.attrsOf (types.attrsOf (pkgs.formats.json {}).type);
      default = {};
      example = {Deployment.coredns.spec.replicas = 3;};
      description = "Fields of the add-ons' objects to override, by the object's kind and name. Attributes are merged with the object's and lists replace its own. Keep the images, which the workers have preloaded.";
    };
    worker = mkOption {
      type = types.deferredModule;
      readOnly = true;
      description = "Module for the service of every worker: the add-ons' images for its architecture and the matching settings of kubelet and the Cilium agent.";
    };
    agentRole = mkOption {
      type = types.str;
      readOnly = true;
      description = "ClusterRole of the Cilium agents, for the registrar's `agentRole`.";
    };
    managedDaemonSets = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      description = "DaemonSets of the add-ons, for the drain controller's `managedDaemonSets`.";
    };
    state = mkOption {
      type = types.raw;
      readOnly = true;
      description = "Module for a declaration of Kubernetes state. It lets the Cilium agents and their operator maintain the endpoints of Pods in the declared namespaces.";
    };
    infrastructure = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      internal = true;
      description = "Bootstrap waves of the add-ons, which the module puts ahead of the service's other infrastructure.";
    };
    grants = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      internal = true;
      description = "The add-ons' roles and bindings in `infrastructure`.";
    };
  };
  config.idr = {
    kubernetes-addons = {
      inherit (own) agentRole managedDaemonSets state infrastructure grants;
      worker = {systemdPackage, ...}: (build (packagesOf systemdPackage) declaration).worker;
    };
    # Workers can enroll only after the Cilium agent's ClusterRole.
    kubernetes-bootstrap.infrastructure = lib.mkBefore cfg.infrastructure;
  };
}
