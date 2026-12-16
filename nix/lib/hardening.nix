# Sandboxes for systemd services. The functions after `defaults` take the
# service's own serviceConfig, which wins over the sandbox.
{lib}: let
  # What also suits a service that shares the host's mount namespace.
  process = {
    NoNewPrivileges = true;
    DevicePolicy = "closed";
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallErrorNumber = "EPERM";
  };
in rec {
  systemCallFilter = ["@system-service" "~@cpu-emulation" "~@debug" "~@keyring" "~@memlock" "~@obsolete" "~@privileged" "~@setuid"];

  # For definitions that the module system merges with the service's own.
  defaults = ambientCapabilities:
    lib.mapAttrs (_: lib.mkDefault) (process
      // {
        DynamicUser = true;
        RemoveIPC = true;
        PrivateTmp = "disconnected";
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = "strict";
        ProtectProc = "invisible";
        UMask = "0077";
        PrivateDevices = true;
        RestrictNamespaces = true;
        SystemCallFilter = systemCallFilter;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        PrivateIPC = true;
        TemporaryFileSystem = ["/dev/shm:rw,nosuid,nodev,noexec,mode=1777"];
      })
    // {
      # Start empty, then add application grants before network confinement
      # subtracts capabilities. A plain mkDefault would lose to its mkAfter.
      CapabilityBoundingSet = lib.mkBefore ([""] ++ lib.toList ambientCapabilities);
    };

  service = serviceConfig: defaults (serviceConfig.AmbientCapabilities or []) // serviceConfig;

  local = serviceConfig:
    service ({
        PrivateNetwork = true;
        RestrictAddressFamilies = ["AF_UNIX"];
        # With ProtectControlGroups=strict, systemd 262 can leave a
        # separate /run writable despite ProtectSystem=strict.
        ReadOnlyPaths = ["/run"];
      }
      // serviceConfig);

  # Adds netlink, with which network services enumerate interfaces and routes.
  network = serviceConfig:
    service ({RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];} // serviceConfig);

  # Keeps the host's mount namespace, which filesystem sandboxing and
  # PrivateIPC (for /dev/mqueue) would replace with a private one.
  hostMounts = serviceConfig: process // serviceConfig;

  # Namespace pins must propagate to the host.
  namespaceManager = serviceConfig:
    hostMounts ({
        RestrictNamespaces = "mnt net";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET"];
        SystemCallFilter = ["@system-service" "@mount" "~@ipc" "pipe" "pipe2" "memfd_create"];
      }
      // serviceConfig);
}
