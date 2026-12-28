{
  top,
  jetstream,
  lower,
  settings,
  state,
  runtime,
  monitor,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.idr.nats;
  inherit (cfg) cluster;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  managed = mesh.enable && cluster.enable;
  native = lower (settings.cluster or {});
  controls = ["listen" "port" "host" "net" "advertise" "cluster_advertise" "routes" "authorization"];
  name = native.name or mesh.id;
  parameters = pkgs.writeText "nats-cluster.json" (builtins.toJSON {
    inherit state runtime monitor;
    inherit (mesh) id;
    directory = mesh.sharedDirectory;
  });
  maintenance = toString (pkgs.writers.writeNu "nats-cluster" (
    builtins.readFile ./cluster.nu + builtins.readFile ./maintenance.nu
  ));
in {
  _class = "service";
  key = toString ./cluster.nix;
  options.idr.nats.cluster = {
    enable = lib.mkEnableOption "automatic discovery of NATS peers on the mesh";
    psk = mkOption {
      type = top.idr-lib.types.secret;
      description = "WireGuard preshared key shared by the NATS servers in this cluster.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 6222;
      description = "TCP port for NATS routes, the same on each server.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !cluster.enable || (mesh.enable && mesh.instanceName != null);
        message = "idr.nats.cluster of ${unit} requires a named mesh instance. Use settings.cluster for native routing outside the mesh.";
      }
      {
        assertion = !managed || (!(settings ? server_name) && !lib.any (key: native ? ${key}) controls);
        message = "Automatic NATS clustering on ${unit} sets server_name, the listener, route URLs and advertisement, and authenticates peers via the mesh. Set idr.mesh.instanceName and idr.nats.cluster.port, or disable automatic clustering to supply native settings.";
      }
      {
        assertion = !managed || (lib.isString name && name != "");
        message = "Set settings.cluster.name of NATS service ${unit} to a stable cluster name or omit it to use the mesh ID.";
      }
    ];
    idr.mesh = mkIf managed {
      instanceName = mkDefault {generate = true;};
      initialInstance = "nats-founder";
      peers.${mesh.id} = {
        inherit (cluster) psk;
        inbound.nats-route = {
          proto = "tcp";
          inherit (cluster) port;
        };
      };
      healthChecks.ready.exec = mkIf jetstream [maintenance "ready" "${parameters}"];
      rolling = {
        enable = mkDefault true;
        maxConcurrency = mkDefault 1;
        restartCheck = mkIf jetstream (mkDefault [
          (lib.getExe' pkgs.util-linux "nsenter")
          "--net=/run/idr-mesh-netns/${unit}/namespace"
          "--"
          maintenance
          "restart"
          "${parameters}"
        ]);
      };
    };
  };
}
