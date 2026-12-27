{
  hardening,
  meshExe,
}: {
  config,
  lib,
  options,
  ...
}: let
  physical = config.idr.network.physical.units;
  cfg = config.idr.mesh;
  port = toString cfg.portRange.from;
  # NixOS replaces both units when the port changes. A transport can hold the
  # new port until netd has moved it, and a switch that restarted one service
  # for all ports would fail with the socket.
  unit = "idr-mesh-health-${port}-dual";
in {
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      networking.firewall.allowedUDPPorts = lib.mkIf (!physical.enabled) [cfg.portRange.from];
      idr.network.physical.extraInputRules = lib.mkIf physical.enabled (physical.uplinkRules "iif" "udp dport ${port}-${toString cfg.portRange.to} accept");

      systemd.sockets.${unit} = physical.socket {
        description = "Mesh UDP health listener";
        aliases = ["idr-mesh-health.socket"];
        wantedBy = ["sockets.target"];
        listenDatagrams = ["0.0.0.0:${port}" "[::]:${port}"];
        socketConfig = {
          BindIPv6Only = "ipv6-only";
          PassPacketInfo = true;
        };
      };

      # Answers probes on the passed sockets only. It is independent of the agent,
      # so an agent restart does not make other hosts move their endpoints.
      systemd.services.${unit} = {
        description = "Mesh UDP health responder";
        aliases = ["idr-mesh-health.service"];
        requires = ["${unit}.socket"];
        after = ["${unit}.socket"];
        stopIfChanged = false;
        serviceConfig = hardening.service {
          ExecStart = "${meshExe} health";
          PrivateNetwork = true;
          PrivateUsers = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          Restart = "on-failure";
          RestartSec = "1s";
        };
      };
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.idr-mesh.units = ["${unit}.socket" "${unit}.service"];
    })
  ]);
}
