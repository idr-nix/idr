{
  lib,
  config,
}: {
  unit,
  description,
  listen,
  destination,
  from ? null,
  to ? null,
  before ? [],
  lifetime,
  socketConfig ? {},
  serviceConfig ? {},
  command ? "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${destination}",
  udp ? false,
}: let
  hardening = import ../systemd/hardening.nix lib;
  place = path: lib.optionalAttrs (path != null) {NetworkNamespacePath = path;};
in {
  socket = lib.recursiveUpdate lifetime {
    inherit description;
    # A namespace is an ordinary service. Waiting for it before
    # sockets.target would create a cycle through basic.target.
    unitConfig.DefaultDependencies = false;
    conflicts = ["shutdown.target"];
    before = ["shutdown.target"] ++ before;
    listenStreams = lib.optionals (!udp) listen;
    socketConfig =
      place from
      // socketConfig
      // lib.optionalAttrs udp {
        ListenDatagram = listen;
        PassPacketInfo = true;
      };
  };
  service = {
    enable = lifetime.enable or true;
    inherit description;
    requires = ["${unit}.socket"];
    after = ["${unit}.socket"];
    # Retain the socket when the forwarding process changes.
    stopIfChanged = false;
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = hardening.service (place to
      // {
        Type =
          if udp
          then "exec"
          else "notify";
        ExecStart = command;
        PrivateUsers = true;
        ProcSubset = "pid";
      }
      // serviceConfig);
  };
}
