# The mesh policy of a template from the same service modules that an ordinary
# workload imports, such as a gateway's client module. The service is evaluated
# for its declarations alone and never becomes a unit.
{
  lib,
  idr-lib,
  pkgs,
}: {
  name,
  ipv6Prefix,
  restrictedEgress,
  modules,
}: let
  inherit (lib) mkOption types;
  raw = default:
    mkOption {
      type = types.raw;
      internal = true;
      visible = false;
      inherit default;
    };
  evaluated = lib.evalModules {
    class = "service";
    specialArgs.systemdPackage = pkgs.systemd;
    modules =
      [
        (lib.importService {inherit pkgs;})
        "${pkgs.path}/nixos/modules/system/service/systemd/service.nix"
        {
          _class = "service";
          # What a machine adds to its services. A Pod has none of the
          # machine's namespaces, units or files.
          options.idr = {
            network = {
              namespace = raw name;
              transparentHosts = raw {};
              effectiveUplinkRoutes = raw (lib.optional (!restrictedEgress) {destinations = ["the Pod's primary network"];});
              links = raw {};
              units = raw [];
              confine = raw false;
            };
            secrets = mkOption {
              type = types.lazyAttrsOf (idr-lib.types.secretNamed (secret: "pod-mesh-${name}--${secret}"));
              default = {};
              internal = true;
              description = "Secrets that client modules of this template generate.";
            };
            secrets-recipients = mkOption {
              type = types.listOf types.raw;
              default = [];
              internal = true;
              description = "Machines of other projects that read this template's SOPS files.";
            };
          };
          config = {
            _module.args.name = name;
            idr.mesh = {inherit ipv6Prefix;};
          };
        }
      ]
      ++ modules;
  };
  service = evaluated.config;
  inherit (service.idr) mesh;
  peers = lib.attrValues mesh.peers;
  unsupported = [
    {
      assertion = mesh.enable;
      message = "The service needs an idr.mesh.id.";
    }
    {
      assertion = !mesh.singleton.enable && !mesh.rolling.enable && mesh.healthChecks == {} && mesh.instanceName == null && mesh.initialInstance == null;
      message = "Kubernetes names, replicates, restarts and checks Pods. Omit the mesh's singleton, rolling, healthChecks, instanceName and initialInstance settings.";
    }
    {
      assertion = mesh.shared == [] && mesh.leases == [] && mesh.declarations == {} && mesh.srv == {} && mesh.units == [] && !mesh.ipv4Placeholder && mesh.tls.caSecret == null;
      message = "Pods have no shared values, leases, declarations, SRV records, units, IPv4 placeholder or certificate authority of the mesh.";
    }
    {
      assertion = lib.all (peer: !peer.link && peer.etcd == null && peer.routes == [] && peer.shared == []) peers;
      message = "Pods reach peers of their own mesh cluster over WireGuard. Omit a peer's link, etcd, routes and shared settings.";
    }
    {
      assertion = service.idr.network.links == {};
      message = "Pods cannot expose a gateway to another namespace of the worker. Omit exposeTo.";
    }
    {
      assertion = lib.all (peer: peer.psk != null && peer.psk ? source) peers;
      message = "Each peer needs a psk with a secret source, which every worker reads.";
    }
  ];
in {
  inherit service;
  assertions = map (a: a // {message = "Pod mesh template ${name}: ${a.message}";}) (service.assertions ++ unsupported);
  policy = {
    inherit (mesh) id etcd weight;
    firewall = {inherit (mesh.firewall) input output;};
    peers =
      lib.mapAttrs (_: peer: {
        # No machine runs this service, so the workers ask for its generated keys.
        psk = idr-lib.secretSourceOf peer.psk // lib.optionalAttrs (peer.psk.source ? generation) {inherit (peer.psk.source) generation;};
        inherit (peer) names maxInstances trust;
        inbound =
          lib.mapAttrs (_: entry: {
            inherit (entry) enable proto;
            port =
              if lib.isInt entry.port
              then entry.port
              else {inherit (entry.port) from to;};
          })
          peer.inbound;
      })
      mesh.peers;
  };
}
