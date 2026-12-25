{
  hardening,
  meshExe,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  physical = config.idr.network.physical.units;
  # Enter only the network namespace: netd must pin workloads in the host mount namespace.
  enter = lib.optionalString physical.enabled "${pkgs.util-linux}/bin/nsenter --net=${physical.path} -- ";
  cfg = config.idr.mesh;
  transport = lib.optional (config.idr.connectivity.enable && cfg.transportFile != null) "idr-connectivity.service";
in {
  config = lib.mkIf cfg.enable {
    environment.etc."idr-mesh/bin/migrate-transport" = lib.mkIf (physical.enabled && config.idr.network.physical.liveMigration) {
      source = pkgs.writers.writeNu "idr-mesh-migrate-transport" {
        makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.iproute2 pkgs.procps pkgs.util-linux pkgs.wireguard-tools])];
      } (builtins.readFile ./migrate-transport.nu);
    };

    # Workload status files. The agent watches the directory from boot.
    systemd.tmpfiles.rules = ["d /run/idr-mesh-netd 0755 root root -"];

    systemd.sockets.idr-mesh-netd = {
      description = "Mesh network daemon socket";
      wantedBy = ["sockets.target"];
      listenStreams = ["/run/idr-mesh-netd.sock"];
      # netd accepts only agent requests from callers other than root.
      socketConfig = {
        SocketGroup = "idr-mesh";
        SocketMode = "0660";
      };
    };

    # The only writer of workload namespaces, WireGuard links, ports, PSK key
    # stores and shared values. systemd starts it on demand and it exits when
    # idle; it never tears anything down on exit, so a restart on switch is
    # harmless. It publishes each up workload's key, port and PSK adverts for
    # the agent.
    systemd.services.idr-mesh-netd = {
      description = "Mesh network daemon";
      requires = ["idr-mesh-netd.socket"] ++ (physical.dependencies.requires or []);
      after = ["idr-mesh-netd.socket" "systemd-modules-load.service"] ++ (physical.dependencies.after or []);
      # A departing workload can activate netd after the switch has
      # enumerated running units. Restart that instance with the agent's
      # protocol and the local prefixes, leaving the socket available.
      partOf = ["idr-mesh-agent.service"] ++ transport;
      before = transport;
      # A switch restarts it once removed workloads are stopped, instead of
      # stopping it and its socket alongside them, so their ctl down reaches it.
      stopIfChanged = false;
      # Port retries recognize the kernel's address-in-use error message.
      environment.LC_ALL = "C";
      environment.IDR_CONNECTIVITY_V4 = lib.mkIf (cfg.transportFile != null) "${config.idr.connectivity.ipv4Prefix}.0.0/16";
      environment.IDR_CONNECTIVITY_V6 = lib.mkIf (cfg.transportFile != null) config.idr.connectivity.ipv6Prefix;
      serviceConfig = hardening.namespaceManager {
        ExecStart = "${enter}${meshExe} netd ${toString (cfg.portRange.from + 1)} ${toString cfg.portRange.to}";
        # CAP_CHOWN gives workloads' shared directories the agent's group.
        CapabilityBoundingSet = ["CAP_CHOWN" "CAP_NET_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH"];
        UMask = "0077";
        # SIGTERM reaches netd alone, which finishes its requests, including their
        # ip, nsenter and wg children, before it exits.
        KillMode = "mixed";
      };
    };
  };
}
