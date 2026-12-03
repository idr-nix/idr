{meshExe}: {
  config,
  lib,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit config lib;};
  cfg = config.idr.mesh;
  port = toString cfg.portRange.from;
  # NixOS replaces the socket when its listen addresses change.
  socket = "idr-mesh-health-${port}-dual";
in {
  config = lib.mkIf cfg.enable {
    networking.firewall.allowedUDPPorts = lib.mkIf (!physical.enabled) [cfg.portRange.from];
    idr.network.physical.extraInputRules = lib.mkIf physical.enabled (physical.uplinkRules "iif" "udp dport ${port}-${toString cfg.portRange.to} accept");

    systemd.sockets.${socket} = physical.socket {
      description = "Mesh UDP health listener";
      aliases = ["idr-mesh-health.socket"];
      wantedBy = ["sockets.target"];
      listenDatagrams = ["0.0.0.0:${port}" "[::]:${port}"];
      socketConfig = {
        Service = "idr-mesh-health.service";
        BindIPv6Only = "ipv6-only";
        PassPacketInfo = true;
      };
    };

    # Answers probes on the passed sockets only. It is independent of the agent,
    # so an agent restart does not make other hosts move their endpoints.
    systemd.services.idr-mesh-health = {
      description = "Mesh UDP health responder";
      requires = ["${socket}.socket"];
      after = ["${socket}.socket"];
      stopIfChanged = false;
      serviceConfig = {
        ExecStart = "${meshExe} health";
        DynamicUser = true;
        PrivateNetwork = true;
        Restart = "on-failure";
        RestartSec = "1s";
      };
    };
  };
}
