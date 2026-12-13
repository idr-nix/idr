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
    serviceConfig =
      place to
      // {
        Type =
          if udp
          then "exec"
          else "notify";
        ExecStart = command;
        DynamicUser = true;
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        UMask = "0077";
        PrivateDevices = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
      }
      // serviceConfig;
  };
}
