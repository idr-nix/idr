# The network between the API servers and the cluster, declared on the API
# server's service. The module gives the API server its part and offers the
# workers theirs.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.kubernetes-api-network;
  server = config.idr.kube-apiserver;
  meshID = types.strMatching "[0-9a-f]{12}";
  build = import ./network.nix {
    inherit (top) idr-lib;
    inherit lib;
  };
  packagesOf = package: top.inputs.nixpkgs.legacyPackages.${package.stdenv.hostPlatform.system};
  declaration = psk: {
    inherit (cfg) advertisements ingress ingressConnections kubelets podCIDRs ports webhookURLs metricsPort;
    egress = {
      inherit (cfg.egress) id port;
      inherit psk;
    };
    apiID = config.idr.mesh.id;
    apiPort = server.port;
    serviceCIDR = lib.head (lib.splitString "," server.serviceClusterIPRange);
  };
  own = build (packagesOf systemdPackage) (declaration cfg.egress.psk);
  # A worker builds its part with its own packages and provides the PSK from
  # its source.
  part = name: {systemdPackage, ...} @ args:
    (build (packagesOf systemdPackage) (declaration (top.idr-lib.secretSourceOf cfg.egress.psk))).${name} args;
  target = {
    id = mkOption {
      type = meshID;
      description = "Mesh ID of the service.";
    };
    port = mkOption {
      type = types.port;
      description = "TCP port of the service.";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  options.idr.kubernetes-api-network = {
    advertisements = mkOption {
      type = types.nonEmptyStr;
      example = "10.200.0.0/24";
      description = ''
        Private IPv4 range that holds the `advertiseAddress` of every API
        server. Workers send connections to any address in it to a ready API
        server over the mesh, so no interface needs to have them. Keep it
        apart from every other range of the cluster and of the machines.
      '';
    };
    ingress = {
      id = mkOption {
        type = meshID;
        default = config.idr.mesh.id;
        defaultText = lib.literalExpression "config.idr.mesh.id";
        description = "Mesh ID at which the workers reach the API: the API servers' own, or that of a TCP gateway in front of them.";
      };
      port = mkOption {
        type = types.port;
        default = server.port;
        defaultText = lib.literalExpression "config.idr.kube-apiserver.port";
        description = "TCP port at which the workers reach the API there.";
      };
    };
    ingressConnections = mkOption {
      type = types.ints.positive;
      default = 1024;
      description = "Most simultaneous connections from the Pods of one worker to the API.";
    };
    egress = {
      id = mkOption {
        type = meshID;
        description = "Mesh ID of the service that the workers' gateways form, through which the API servers call webhooks and aggregated APIs.";
      };
      port = mkOption {
        type = types.port;
        description = "TCP port of these gateways.";
      };
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "Preshared key between the API servers and these gateways. It carries its source, as the secrets of `idr.secrets` do: the workers' machines provide it too.";
      };
    };
    kubelets = mkOption {
      type = types.attrsOf types.port;
      example = lib.literalExpression ''{''${top.self.idr.meta.roles.workers.poolId} = 10250;}'';
      description = "Kubelet port of each worker pool, by the pool's mesh ID.";
    };
    podCIDRs = mkOption {
      type = types.listOf types.nonEmptyStr;
      example = ["10.61.0.0/16" "fd63::/96"];
      description = "Pod ranges of the cluster.";
    };
    ports = mkOption {
      type = types.listOf types.port;
      example = [443];
      description = "Service ports that the API servers may call, for webhooks and aggregated APIs.";
    };
    webhookURLs = mkOption {
      type = types.attrsOf (types.submodule {options = target;});
      default = {};
      example = lib.literalExpression ''{"admission.example.org:443" = {id = top.self.idr.meta.roles.egress.egressId; port = 8443;};}'';
      description = ''
        Mesh peer of the API servers for each webhook that is registered
        with a `url`, by the URL's host and port. With any entry, the API
        servers call no other URL.
      '';
    };
    metricsPort = mkOption {
      type = types.port;
      default = 9902;
      description = "Loopback port at which each proxy of the network serves its metrics.";
    };
    worker = mkOption {
      type = types.deferredModule;
      readOnly = true;
      description = "Module for the service of every worker: its Pods and its own components reach the API through it.";
    };
    gateway = mkOption {
      type = types.deferredModule;
      readOnly = true;
      description = "Module for the services of the workers that carry the API servers' calls into the cluster.";
    };
    physicalInputRules = mkOption {
      type = types.lines;
      readOnly = true;
      description = "Rules for `idr.network.physical.extraInputRules` of a worker on the private IPv4 network: they let its Pods reach the API port through the advertised range.";
    };
  };
  config = lib.mkMerge [
    {
      idr.kubernetes-api-network = {
        worker = part "worker";
        gateway = part "gateway";
        inherit (own) physicalInputRules;
      };
    }
    (own.api {inherit config;})
  ];
}
