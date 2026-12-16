# Runs Cilium's CNI plugin on the host for a worker whose runtime has a user
# namespace of its own. The network namespace stays the host's, so that the
# worker can change neither its links nor its firewall.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName;
  cilium = config.idr.cilium;
  cfg = cilium.broker;
  broker = top.self.packages.${system}.idr-cilium-broker;
  # The agent's runtime directory, below the short name of its datapath.
  agent = config.idr.sharedMounts.${cilium.cni.sharedMount}.source;
  base = "/run/idr-cni/${baseNameOf (dirOf agent)}";
  metrics = "/run/${unit}-broker/broker.prom";
  settings = pkgs.writeText "cilium-broker.json" (builtins.toJSON {
    cilium = {
      plugin = "${cilium.package}/opt/cni/bin/cilium-cni";
      pluginDirectories = ["${cilium.package}/opt/cni/bin" "${pkgs.cni-plugins}/bin"];
      configuration = "/run/cilium/cni/05-cilium.conflist";
      pins = "${base}/pins";
    };
    inherit (cfg) registration;
    view = cfg.worker.source;
    client = "${broker}/bin/idr-cilium-cni";
    records = "${base}/records";
    metrics =
      if config.idr.telemetry.collecting
      then metrics
      else null;
  });
  chaining = name: lib.trim (toString (cilium.settings.${name} or ""));
in {
  _class = "service";
  imports = [top.self.modules.service.telemetry];
  options.idr.cilium.broker = {
    enable = lib.mkEnableOption "running Cilium's CNI plugin on the host for a container runtime in a user namespace of its own";
    registration = mkOption {
      type = types.externalPath;
      example = "/run/idr-kubernetes-runtime/worker.json";
      description = "Root-owned version 1 JSON file describing the running worker with generation, isolation, namespaces.user, namespaces.net and ids.root. The broker serves only the root of that user namespace, and nobody while the file is absent.";
    };
    worker = mkOption {
      type = types.raw;
      readOnly = true;
      description = "What the worker needs: the host directory source to bind read-only at target in its mount namespace, and the unit that creates it.";
    };
  };
  config = lib.mkMerge [
    {
      idr.cilium.broker.worker = {
        source = "${base}/worker";
        target = "/run/cilium";
        unit = "${unit}-broker.socket";
      };
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = lib.elem (chaining "cni-chaining-mode") ["" "none"] && chaining "cni-chaining-target" == "";
          message = "Cilium ${unit} must be the first CNI plugin of an isolated worker. Another plugin cannot change the worker's network there. Cilium serves hostPort itself with kube-proxy-replacement.";
        }
      ];
      idr.network.units = ["broker"];
      idr.telemetry = {
        metrics.cni-broker = {
          format = "prometheus";
          file = metrics;
        };
        alerts.cilium-broker.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          CiliumBrokerFailing = {
            expr = ''sum by (machine, source, command, outcome) (increase(idr_cni_request_duration_seconds_count{source="${unit}",outcome!="success"}[15m])) > 0'';
            for = "15m";
            annotations.summary = "{{ $labels.command }} requests of the isolated worker at ${unit} keep failing on {{ $labels.machine }} ({{ $labels.outcome }}).";
          };
          CiliumBrokerSlow = {
            expr = ''sum by (machine, source) (rate(idr_cni_request_duration_seconds_sum{source="${unit}",command="add"}[10m])) / sum by (machine, source) (rate(idr_cni_request_duration_seconds_count{source="${unit}",command="add"}[10m])) > 30'';
            for = "10m";
            annotations.summary = "Attaching a Pod to the network of ${unit} takes over 30 seconds on {{ $labels.machine }}.";
          };
        };
      };
      # The worker keeps its bind mount of the directory, so the directory
      # outlives the broker. The runtime watches cni from its own start. A
      # request waits in the socket during a restart of the broker.
      systemd.sockets.broker = {
        description = "CNI requests of the isolated worker at ${unit}";
        wantedBy = ["sockets.target"];
        socketConfig = {
          ExecStartPre = [
            "${pkgs.coreutils}/bin/install -d -m 0700 /run/idr-cni ${base} ${base}/records"
            "${pkgs.coreutils}/bin/install -d -m 0755 ${base}/worker ${base}/worker/bin ${base}/worker/cni"
          ];
          ListenSequentialPacket = "${base}/worker/cni.sock";
          # Only the worker's mount namespace shows the directory, and the
          # broker checks each caller's user namespace.
          SocketMode = "0666";
        };
      };
      systemd.services.broker = {
        description = "Cilium CNI broker of the isolated worker at ${unit}";
        wantedBy = ["${unit}.service"];
        partOf = [cilium.cni.lifetime];
        requires = ["${unit}-broker.socket"];
        after = [cilium.cni.lifetime "${unit}-broker.socket"];
        stopIfChanged = false;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = {
          User = "root";
          # The socket must not start a datapath that is not wanted. This skips
          # the unit rather than failing it: a switch that changes both units
          # restarts the broker while the datapath is stopped. The agent then
          # starts the broker.
          ExecCondition = "+${systemdPackage}/bin/systemctl is-active --quiet ${cilium.cni.lifetime}";
          ExecStart = "${broker}/bin/idr-cilium-broker ${settings}";
          Restart = "on-failure";
          RestartSec = 2;
          # Accepted requests end first. Cilium may need two minutes.
          KillMode = "mixed";
          TimeoutStopSec = "150s";
          RuntimeDirectory = "${unit}-broker";
          BindPaths = ["${agent}:/run/cilium"];
          TemporaryFileSystem = ["${base}/pins:mode=0700"];
          # Cilium sets sysctls of the Pod's namespace and delegated IPAM
          # plugins keep state in /var, so both stay writable.
          ProtectSystem = "full";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_SYS_PTRACE"];
          RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK" "AF_INET" "AF_INET6"];
          RestrictNamespaces = "net";
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          SystemCallArchitectures = "native";
          ProtectClock = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          PrivateDevices = true;
        };
      };
    })
  ];
}
