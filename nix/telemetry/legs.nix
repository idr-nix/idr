# Push sockets pass traffic between namespaces over TCP. For pulls only
# the collector's scrape gateway can open the Unix sockets to the proxies.
{plan}: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.telemetry;
  proxy = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd";
  creators = namespaces: map (namespace: cfg.namespaces.${namespace}.unit) (lib.filter (namespace: cfg.namespaces ? ${namespace}) namespaces);
  inNamespace = namespace: lib.optionalAttrs (namespace != null) {NetworkNamespacePath = namespace;};
  describe = leg:
    if leg.kind == "pull"
    then "Telemetry of ${leg.source}: the collector's connections to ${leg.destination}"
    else "Telemetry of ${leg.source}: ${leg.carries} to the collector";
  units = leg: let
    namespaces = lib.unique (lib.filter (namespace: namespace != null) [leg.socketNamespace leg.proxyNamespace]);
    # A leg lives while both namespaces exist and pins neither: wanting or
    # requiring a namespace's unit would keep a stopped workload's namespace,
    # and with it the workload's registration.
    lifetime = {
      wantedBy = ["multi-user.target"] ++ creators namespaces;
      after = creators namespaces;
      partOf = creators namespaces;
      unitConfig.ConditionPathExists = namespaces;
    };
  in {
    socket = lib.recursiveUpdate lifetime {
      description = describe leg;
      # A socket's default Before=sockets.target closes an ordering cycle
      # through basic.target with a namespace unit that is an ordinary
      # service, and systemd then drops a start job at boot.
      unitConfig.DefaultDependencies = false;
      conflicts = ["shutdown.target"];
      before = ["shutdown.target"] ++ leg.before;
      listenStreams =
        if leg.kind == "pull"
        then [leg.socketPath]
        else leg.listen;
      socketConfig =
        if leg.kind == "pull"
        then {
          SocketGroup = "idr-telemetry-pulls";
          SocketMode = "0660";
          RemoveOnStop = true;
        }
        else inNamespace leg.socketNamespace;
    };
    service = {
      description = describe leg;
      requires = ["${leg.name}.socket"];
      after = ["${leg.name}.socket"];
      # A deployment that changes the proxy restarts it and keeps its socket:
      # stopped first, the socket would go down with it and refuse connections
      # meanwhile.
      stopIfChanged = false;
      # A start that fails while a namespace is replaced must not fail the
      # socket for good.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig =
        inNamespace leg.proxyNamespace
        // {
          Type = "notify";
          ExecStart = "${proxy} ${lib.optionalString (leg.kind == "pull") "--exit-idle-time=90s "}${leg.destination}";
          DynamicUser = true;
          CapabilityBoundingSet = "";
          NoNewPrivileges = true;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
          IPAddressDeny = "any";
          IPAddressAllow = leg.address;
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
          SystemCallErrorNumber = "EPERM";
          SystemCallFilter = ["@system-service" "~@privileged"];
        };
    };
  };
in {
  imports = [(lib.modules.importApply ./scrape.nix {inherit plan;})];
  config.systemd = {
    sockets = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).socket) plan.legs);
    services = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).service) plan.legs);
  };
}
