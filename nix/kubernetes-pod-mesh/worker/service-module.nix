top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = "${top.self.packages.${system}.idr-pod-mesh}/bin/idr-pod-mesh";
  unit = config.systemd.unitName;
  node = config.idr.kubernetes-node;
  cfg = node.podMesh;
  inherit (config.services) containerd kubelet cilium;
  kl = kubelet.idr.kubelet;
  manager = config.services.pod-mesh.systemd.unitName;
  run = "/run/idr-pod-mesh/${unit}";
  binDir = "${run}/worker/bin";
  metricsFile = "/run/${manager}/metrics.prom";
  physical = node.transport.physical != null;
  templates = lib.attrValues cfg.templates;
  # netd's names allow 96 characters.
  profile = name: "${
    if lib.stringLength unit <= 55
    then unit
    else top.idr-lib.shortHash 32 unit
  }.${name}";
  inherit (import ../names.nix) signals;
  reload = r: {
    signal = signals.${r.signal};
    inherit (r) check timeoutSeconds;
    onFailure = r.onFailure or "Serve";
    coordinated = r.coordinated or false;
  };
  noReload = reload {
    signal = "SIGHUP";
    check = [];
    timeoutSeconds = 60;
  };
  reloadOf = value:
    if value.reload or null == null
    then noReload
    else reload value.reload;
  # In automatic mode this client is only good for requesting a certificate.
  preissued =
    if kl.credentials.mode == "preissued"
    then kl.credentials.api.client
    else null;
  settings = pkgs.writeText "pod-mesh-${unit}.json" (builtins.toJSON {
    inherit unit run metricsFile;
    # The machine's mesh command, in its current version.
    meshControl = ["/run/current-system/sw/bin/idr-mesh" "ctl"];
    identityFile = toString node.identityFile;
    runtimeFile = toString node.runtimeFile;
    cniConfig = "${cilium.idr.sharedMounts.${cilium.idr.cilium.cni.sharedMount}.source}/cni/05-cilium.conflist";
    client =
      if preissued == null
      then null
      else {
        certificate = toString preissued.cert.path;
        key = toString preissued.certKey.path;
      };
    api = {
      inherit (node.api) server tlsServerName;
      # Public, but not necessarily readable by every user.
      caFile = "/run/credentials/${manager}.service/ca";
    };
    dns = {
      inherit (cfg.dns) address;
      upstreams = kl.settings.clusterDNS or [];
    };
    capacity = node.podMeshCapacity;
    inherit (cfg) scheduleCapacity;
    templates =
      lib.mapAttrs (name: t: {
        inherit (t) generation shared required dns;
        profile = profile name;
        serviceID = t.mesh.id;
        trust =
          if t.trust or null == null
          then null
          else {
            inherit (t.trust) onChange;
            reload = reloadOf t.trust;
          };
        credentials =
          lib.mapAttrs (_: c: {
            inherit (c) generation delivery file secret onChange;
            reload = reloadOf c;
          })
          t.credentials;
      })
      cfg.templates;
  });
  projected = lib.concatLists (lib.mapAttrsToList (name: t:
    lib.mapAttrsToList (credential: c: {
      id = "${name}.${credential}";
      secret = c.source;
    }) (lib.filterAttrs (_: c: c.source != null) t.credentials))
  cfg.templates);
  alerts = import ./alerts.nix manager;
  raw = types.attrsOf types.raw;
  hardening = {
    NoNewPrivileges = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    PrivateTmp = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectSystem = "strict";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    UMask = "0077";
  };
in {
  options.idr.kubernetes-node = {
    podMesh = mkOption {
      type = types.nullOr (types.submodule {
        freeformType = raw;
        options.templates = mkOption {
          default = {};
          description = "Templates that this worker offers to Pods, by name.";
          type = types.attrsOf (types.submodule {
            freeformType = raw;
            options.credentials = mkOption {
              default = {};
              description = "Credentials that bindings can grant to containers.";
              type = types.attrsOf (types.submodule {
                freeformType = raw;
                options.source = mkOption {
                  type = types.nullOr top.idr-lib.types.secret;
                  default = null;
                  description = "Secret that the worker projects into Pods, null when a Kubernetes Secret delivers it.";
                };
              });
            };
          });
        };
      });
      default = null;
      description = "Worker part of the Pod mesh, which the `workerModule` of its controller's `idr.kubernetes-pod-mesh.declaration` sets. Null attaches no Pods to the mesh.";
    };
    podMeshCapacity = mkOption {
      type = types.ints.positive;
      default = kl.settings.maxPods or 110;
      defaultText = lib.literalMD "`maxPods` of kubelet's `settings`";
      description = "Most Pods of this worker that the mesh holds at once. Each takes a port of `idr.mesh.portRange`. A value below kubelet's `maxPods`, also one that a budget sets, needs `scheduleCapacity` in the Pod mesh declaration.";
    };
    podMeshProfiles = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      readOnly = true;
      description = "Name in `idr.mesh.templates` of each of the worker's templates.";
    };
    podMeshGroup = mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      description = "Group that only the worker's Pod mesh manager belongs to.";
    };
  };

  config = lib.mkMerge [
    {
      idr.kubernetes-node = {
        podMeshProfiles = lib.mapAttrs (name: _: profile name) (
          if cfg == null
          then {}
          else cfg.templates
        );
        podMeshGroup = "idr-pod-mesh-${top.idr-lib.shortHash 12 unit}";
      };
    }
    (lib.mkIf (cfg != null) {
      assertions = [
        {
          assertion = cfg.version == 1;
          message = "Worker ${unit} cannot read version ${toString cfg.version} of the Pod mesh declaration.";
        }
        {
          assertion = lib.hasPrefix "127." cfg.dns.address;
          message = "Worker ${unit} answers Pod DNS inside each Pod. Set dns.address of the Pod mesh to a loopback address such as 127.0.0.53.";
        }
        {
          assertion = !lib.any (t: t.dns) templates || (kl.settings.clusterDNS or []) != [];
          message = "Worker ${unit} needs kubelet settings.clusterDNS for the names that its attached Pods resolve outside the mesh.";
        }
        {
          assertion = cfg.scheduleCapacity || kl.flags ? config-dir || node.podMeshCapacity >= (kl.settings.maxPods or 110);
          message = "Worker ${unit} runs more Pods than podMeshCapacity. Set scheduleCapacity in the Pod mesh declaration, so that the scheduler counts attached Pods.";
        }
        {
          assertion = lib.all (c: (c.delivery == "Projection") == (c.source != null)) (lib.concatMap (t: lib.attrValues t.credentials) templates);
          message = "Worker ${unit} needs a source for each projected Pod mesh credential and none for a Kubernetes Secret.";
        }
        {
          assertion = !lib.any (t: t.restrictedEgress or false) templates || config.idr.network.effectiveUplinkRoutes == [];
          message = "Worker ${unit} has uplink routes, by which Pods of a template with restrictedEgress could bypass its egress proxy. Implement that template on workers without them.";
        }
      ];

      # The budget can raise maxPods past what evaluation sees.
      services.kubelet.idr.kubelet.maxPodsLimit = lib.mkIf (!cfg.scheduleCapacity) (lib.mkForce (lib.min node.podSlots node.podMeshCapacity));
      services.cilium.idr.cilium.chainedPlugins = [
        {
          type = "idr-pod-mesh-cni";
          capabilities."io.kubernetes.cri.pod-annotations" = true;
          sockets = "${run}/worker";
        }
      ];
      services.containerd = {
        # A store path here would change the runtime's identity, and drain the
        # worker, on every update. The helper keeps the link current.
        idr.containerd.settings.plugins."io.containerd.cri.v1.runtime".cni.bin_dirs = [binDir];
        systemd.service = {
          wants = ["${manager}-host.service"];
          after = ["${manager}-host.service"];
        };
      };

      services.pod-mesh = {
        _class = "service";
        imports = [top.self.modules.service.telemetry];
        idr.preset.enable = false;
        idr.slice = {
          enable = true;
          inherit (config.idr.slice) name;
        };
        idr.network =
          if physical
          then {placement = "physical";}
          else {join = unit;};
        idr.secrets-used = map (p: p.secret) projected;
        idr.telemetry.metrics.pod-mesh = {
          format = "prometheus";
          file = metricsFile;
        };

        idr.telemetry.alerts."idr-${manager}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;

        process.argv = [program "manager" "${settings}" "/var/lib/idr-pod-mesh/${unit}"];
        systemd.service = {
          description = "Pod mesh of Kubernetes worker ${unit}";
          after = ["${manager}-host.socket" "${manager}-add.socket"];
          requires = ["${manager}-host.socket" "${manager}-add.socket"];
          stopIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig =
            hardening
            // {
              Type = "notify";
              Restart = "always";
              RestartSec = "2s";
              DynamicUser = true;
              LoadCredential = "ca:${node.api.caFile}";
              SupplementaryGroups = [node.podMeshGroup];
              StateDirectory = "idr-pod-mesh/${unit}";
              StateDirectoryMode = "0700";
              RuntimeDirectory = ["idr-pod-mesh/${unit}/manager" manager];
              RuntimeDirectoryMode = "0700";
              # Pods' name server sockets outlive the process, and queries
              # wait in them.
              FileDescriptorStoreMax = 8 * node.podMeshCapacity;
              LimitNOFILE = 65536;
              CapabilityBoundingSet = "";
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
              PrivateDevices = true;
              ProcSubset = "pid";
              ProtectProc = "invisible";
              SystemCallFilter = ["@system-service" "~@privileged"];
            };
        };

        systemd.sockets = {
          host = {
            description = "Host operations for the Pod mesh of ${unit}";
            wantedBy = ["sockets.target"];
            socketConfig = {
              ListenSequentialPacket = "${run}/host.sock";
              FileDescriptorName = "host";
              SocketMode = "0660";
              SocketGroup = node.podMeshGroup;
            };
          };
          # The directory above these two admits the worker's root alone.
          release = {
            description = "Release of Pod sandboxes of ${unit}";
            wantedBy = ["sockets.target"];
            socketConfig = {
              Service = "${manager}-host.service";
              ListenSequentialPacket = "${run}/worker/del.sock";
              FileDescriptorName = "del";
              SocketMode = "0666";
            };
          };
          add = {
            description = "Attachment of Pod sandboxes of ${unit}";
            wantedBy = ["sockets.target"];
            socketConfig = {
              Service = "${manager}.service";
              ListenSequentialPacket = "${run}/worker/add.sock";
              FileDescriptorName = "add";
              SocketMode = "0666";
            };
          };
        };

        systemd.services.host = {
          description = "Host operations for the Pod mesh of ${unit}";
          partOf = ["${unit}-namespaces.service"];
          # Its view of the host is made once, at its start. Kubelet state that
          # is missing then would stay read-only.
          wants = ["${manager}-release.socket" "${kubelet.systemd.unitName}-storage.service"];
          requires = ["${manager}-host.socket"];
          after = ["${manager}-host.socket" "${manager}-release.socket" "${unit}-namespaces.service" "${kubelet.systemd.unitName}-storage.service"];
          path = [systemdPackage];
          stopIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig =
            hardening
            // {
              ExecStart = lib.escapeShellArgs [program "host" "${settings}"];
              Sockets = ["${manager}-host.socket" "${manager}-release.socket"];
              Restart = "on-failure";
              RestartSec = "1s";
              User = "root";
              # Cilium translates the addresses of Services for sockets that
              # were created in the worker's slice.
              Slice = "${config.idr.slice.name}.slice";
              ReadWritePaths = [run "-/var/lib/idr-kubelet"];
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
              # Its filter refuses openat2, which confines paths in the
              # worker's directories.
              RestrictSUIDSGID = false;
              # Joining a network namespace, sockets on port 53, and the files
              # and the mount view of a kubelet with other host IDs.
              RestrictNamespaces = "net";
              CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_CHOWN" "CAP_FOWNER" "CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE"];
            };
        };

        systemd.services.credentials = {
          enable = projected != [];
          description = "Pass current credentials to the Pod mesh of ${unit}";
          # No Pod can need a credential before the worker has namespaces,
          # which start this again once they exist.
          wantedBy = ["multi-user.target" "${node.namespacesUnit}.service"];
          unitConfig.ConditionPathExists = toString node.runtimeFile;
          # A failed start of the manager must not cancel this one for good.
          # An enrolling worker registers its kubelet in agent-token.
          after = ["${node.namespacesUnit}.service" "${unit}-agent-token.service" "${manager}.service"] ++ map (p: p.secret.restartTarget) projected;
          wants = ["${manager}.service"] ++ map (p: p.secret.restartTarget) projected;
          restartTriggers = [settings];
          serviceConfig =
            hardening
            // {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "root";
              ExecStart = lib.escapeShellArgs [program "credentials" "${settings}"];
              Restart = "on-failure";
              RestartSec = "5s";
              TimeoutStartSec = 480 + lib.foldl' lib.max 0 (lib.concatMap (t: map (c: (reloadOf c).timeoutSeconds) (lib.attrValues t.credentials)) templates);
              LoadCredential = map (p: "${p.id}:${toString p.secret.path}") projected;
              CapabilityBoundingSet = ["CAP_DAC_OVERRIDE"];
              RestrictAddressFamilies = ["AF_UNIX"];
            };
        };
      };
    })
    (lib.optionalAttrs (options.idr.kubernetes-drain ? capabilities) {
      # Certification connects to the manager's private socket. Its
      # dynamic user owns the socket, so read access alone is insufficient.
      systemd.services = lib.mkIf (cfg != null && templates != [] && (config.idr.kubernetes-drain.rolling.enable or false)) {
        certify.serviceConfig.CapabilityBoundingSet = (import ../../kubernetes-drain/worker-service.nix top).local.CapabilityBoundingSet;
      };
      idr.kubernetes-drain.capabilities = lib.mkIf (cfg != null) (lib.mapAttrs' (name: t:
        lib.nameValuePair t.capability [program "certify" "${settings}" name t.generation])
      cfg.templates);
    })
  ];
}
