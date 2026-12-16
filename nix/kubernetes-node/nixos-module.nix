top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  program = lib.getExe (pkgs.callPackage ./runtime {});
  machine = "/etc/idr-kubernetes-ids.json";
  idState = "/var/lib/idr-kubernetes-ids";
  idMetrics = "/run/idr-kubernetes-ids/metrics.prom";
  # Operator commands: status [--json], retire UNIT [--confirm].
  ids =
    pkgs.writers.writeNuBin "idr-kubernetes-ids" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [config.systemd.package])];
    } ''
      def --wrapped main [...args: string] {
        exec ${program} ids ...$args ${machine}
      }
    '';
  nixIds = config.nix.settings.auto-allocate-uids or false;
  declared = top.idr-lib.concatMapServices (unit: service:
    lib.optional (service.idr ? kubernetes-node) {
      inherit unit service;
      state = service.idr.stateDirectories.default;
      mapped = service.idr.dataDirs ? default;
    })
  config.system.services;
  enabled = lib.partition (w: config.systemd.services.${w.unit}.enable) declared;
  workers = enabled.right;
  keepIds = declared != [] || config.idr.kubernetes-node.ids.keepRegistry;
  checkIds = [program "ids" "check" (toString subordinate) (toString config.environment.etc."idr-kubernetes-ids.json".source)];
  persist = config.idr.preset.impermanence.persistDir or "/persist";
  range = owner: first: count: {inherit owner first count;};
  users = lib.filter (user: user.enable) (lib.attrValues config.users.users);
  # The worker's first slot must never be host root, even in a custom pool.
  high = id: id != null && id >= 65536;
  others =
    [(range "host accounts" 0 65536)]
    ++ map (u: range "user ${u.name}" u.uid 1) (lib.filter (u: high u.uid) users)
    ++ map (g: range "group ${g.name}" g.gid 1) (lib.filter (g: high g.gid) (lib.attrValues config.users.groups))
    ++ lib.optional nixIds (range "the machine's nix-daemon" (config.nix.settings.start-id or 872415232) (config.nix.settings.id-count or 8388608))
    # nspawn maps 65,536 IDs from a container's base.
    ++ lib.concatLists (lib.mapAttrsToList (name: container:
      lib.optional (lib.isInt container.privateUsers) (range "container ${name}" container.privateUsers 65536))
    config.containers);
  excluded = map (r: removeAttrs r ["owner"]) others;
  picked = lib.attrNames (lib.filterAttrs (_: container: container.privateUsers == "pick") config.containers);
  # Subordinate IDs of everyone else in this configuration. Activation writes
  # them to /etc without regard to the reservations, which only the machine
  # knows.
  subordinate = pkgs.writeText "subordinate-ids.json" (builtins.toJSON {
    ranges =
      others
      ++ lib.concatMap (user:
        map (r: range user.name r.startUid r.count) user.subUidRanges
        ++ map (r: range user.name r.startGid r.count) user.subGidRanges)
      users;
    # Only the NixOS users activation script gives these predictable IDs.
    automatic = lib.optionals (!config.systemd.sysusers.enable && !config.services.userborn.enable) (map (user: user.name) (lib.filter (user: user.autoSubUidGidRange) users));
  });
  # The host IDs of every reservation, systemd's range for containers.
  rangeType = types.submodule {
    options = {
      first = mkOption {
        type = types.ints.unsigned;
        description = "First host UID and GID.";
      };
      count = mkOption {
        type = types.ints.positive;
        description = "Number of IDs.";
      };
    };
  };
  # Where a service's state lives across reboots, for retirement checks.
  durable = service: path:
    if service.idr.dataDirs ? default
    then service.idr.dataDirs.default.path
    else if config.idr.preset.impermanence.enable or false
    then "${persist}${path}"
    else path;
  # IDR merges slice settings from all participants and applies them live.
  # A bound on an ancestor can constrain every worker below it.
  bounds = slice: let
    parts = lib.splitString "-" slice;
    ancestors = ["-"] ++ lib.imap1 (n: _: lib.concatStringsSep "-" (lib.take n parts)) parts;
    limits = [
      "CPUQuota"
      "CPUQuotaPeriodSec"
      "AllowedCPUs"
      "AllowedMemoryNodes"
      "MemoryHigh"
      "MemoryMax"
      "MemorySwapMax"
      "MemoryZSwapMax"
      "TasksMax"
      "DevicePolicy"
      "DeviceAllow"
    ];
  in
    lib.genAttrs ancestors (name:
      lib.filterAttrs (key: _: lib.elem key limits)
      (config.systemd.slices.${name}.sliceConfig or {}));
  services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [
        ({
          config,
          options,
          ...
        }: let
          limits = bounds config.idr.slice.name;
          kubelet = config.services.kubelet.idr.kubelet.settings;
          snapshotter = config.services.containerd.idr.containerd.nixSnapshotter;
          # Kubelet offers what the slices around it leave of the machine,
          # unless a static manager pins its reservation.
          limited = keys: static: let
            bounded = attrs: lib.any (k: attrs ? ${k}) keys;
          in
            (lib.length workers > 1 && !bounded limits.${config.idr.slice.name})
            || (static && lib.any bounded (lib.attrValues limits));
        in {
          options.services = services;
          config = lib.optionalAttrs (options.idr ? kubernetes-node) {
            services.containerd = {
              idr.drain.triggers = [(builtins.toJSON limits)];
              # The worker's own root pulls from the cache. It cannot write to
              # /root and reads a secret file only through its group.
              systemd.services = lib.mkIf (config.idr.kubernetes-node.isolation == "userNamespace" && snapshotter.enable && snapshotter.cache != null) {
                nix-snapshotter = {
                  environment.NIX_CACHE_HOME = "${dirOf snapshotter.socket}/nix";
                  serviceConfig.SupplementaryGroups = lib.optional (snapshotter.cache.netrcFile != null) snapshotter.cache.netrcFile.group;
                };
              };
            };
            idr.kubernetes-node.retirementPaths = [
              (durable config config.idr.stateDirectories.default)
              (durable config.services.kubelet config.services.kubelet.idr.stateDirectories.default)
              (durable config.services.containerd config.services.containerd.idr.containerd.paths.root)
            ];
            services.kubelet.idr.kubelet.requiredReservations =
              lib.optional (limited ["CPUQuota" "AllowedCPUs"] ((kubelet.cpuManagerPolicy or "") == "static")) "cpu"
              ++ lib.optional (limited ["MemoryMax"] ((kubelet.memoryManagerPolicy or "") == "Static")) "memory";
          };
        })
      ];
    });
  };
in {
  imports = [top.self.modules.nixos.private-groups];
  options.system.services = services;
  options.idr.kubernetes-node.ids.keepRegistry = lib.mkEnableOption "access to the local worker ID reservations, monitoring and retirement command after removing the last worker";
  options.idr.kubernetes-node.ids.ranges = mkOption {
    type = types.listOf rangeType;
    default = [
      {
        first = 524288;
        count = 1879048192 - 524288;
      }
    ];
    description = ''
      Host UIDs and GIDs from which Kubernetes workers on this machine
      reserve their own and their Pods' ranges. The default is systemd's
      range for containers. The first 65,536 IDs, fixed UIDs and GIDs
      of NixOS accounts, subordinate ranges in /etc/subuid and
      /etc/subgid, Nix's automatic build IDs and NixOS containers with a
      numeric privateUsers are left out.
    '';
  };
  config = lib.mkMerge [
    {
      # Enrolled kubelets read their bootstrap token and serving pair through it.
      idr.privateGroups = lib.concatMap (w: let
        group = w.service.idr.kubernetes-enrollment.kubeletGroup or null;
      in
        lib.optional (group != null) {
          name = group;
          owner = "kubelet credentials of ${w.unit}";
        })
      declared;
    }
    (lib.optionalAttrs (options ? idr.kubernetes-drain.preDrainChecks) {
      idr.kubernetes-drain.preDrainChecks = lib.optional keepIds checkIds;
    })
    (lib.mkIf keepIds {
      assertions = [
        {
          assertion = picked == [];
          message = "Give the containers ${lib.concatStringsSep ", " picked} a numeric privateUsers base. With \"pick\", nspawn can choose host IDs that Kubernetes workers reserve on this machine.";
        }
        {
          assertion = lib.allUnique (lib.concatMap (w: [
              w.service.idr.kubernetes-node.runtimeFile
              w.service.services.kubelet.idr.kubelet.podRanges.directory
            ])
            workers);
          message = "Choose distinct Kubernetes worker runtime paths. A worker named pool.json needs a directory where pool writes its runtime file.";
        }
        {
          assertion = let
            modes = lib.partition (w: w.service.idr.kubernetes-node.isolation == "host") workers;
            sources = w: map (b: toString b.source) (lib.filter (b: b.create) w.service.idr.kubernetes-node.binds);
            # Each isolated worker has its own root. Host workers share one.
            host = lib.unique (lib.concatMap sources modes.right);
          in
            lib.allUnique (host ++ lib.concatMap (w: lib.unique (sources w)) modes.wrong);
          message = "Give each Kubernetes worker with a user namespace its own binds.create sources. Each worker takes ownership of the directories it creates.";
        }
      ];
      system.preSwitchChecks.idr-kubernetes-ids = lib.escapeShellArgs checkIds;
      environment.etc."idr-kubernetes-ids.json".text = builtins.toJSON {
        pool = config.idr.kubernetes-node.ids.ranges;
        inherit excluded;
        disabled = map (w: w.unit) enabled.wrong;
        workers = lib.listToAttrs (map (w:
          lib.nameValuePair w.unit {
            slots = w.service.idr.kubernetes-node.podSlots;
            inherit (w.service.idr.kubernetes-node) isolation;
          })
        workers);
        defaultSlots = import ./default-pod-slots.nix;
        stateDirectory = idState;
        metricsFile = idMetrics;
      };
      environment.systemPackages = [ids];
      systemd.tmpfiles.rules = ["d /run/idr-kubernetes-ids 0755 root root -"];
      systemd.services.idr-kubernetes-ids = {
        description = "Report the host ID reservations of Kubernetes workers";
        unitConfig.RequiresMountsFor = [idState];
        serviceConfig = top.idr-lib.hardening.service {
          Type = "oneshot";
          DynamicUser = false;
          PrivateNetwork = true;
          RestrictAddressFamilies = ["none"];
          StateDirectory = lib.removePrefix "/var/lib/" idState;
          StateDirectoryMode = "0700";
          ReadWritePaths = [(dirOf idMetrics)];
          ExecStart = "${program} ids refresh ${machine}";
        };
      };
      systemd.timers.idr-kubernetes-ids = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "5min";
        };
      };
    })
    (lib.optionalAttrs (options.idr ? telemetry.sources) {
      idr.telemetry.sources.kubernetes-ids = lib.mkIf keepIds {
        units = ["idr-kubernetes-ids.service"];
        metrics.reservations = {
          format = "prometheus";
          file = idMetrics;
        };
        alerts.kubernetes-ids.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          KubernetesIdsUnusedUnderPressure = {
            expr = ''max by (machine) (idr_kubernetes_ids_allocated{kind="uid"} / idr_kubernetes_ids_capacity{kind="uid"}) > 0.8 and on (machine) count by (machine) (idr_kubernetes_ids_unused_seconds > 0) > 0'';
            for = "1h";
            labels.severity = "warning";
            annotations.summary = "Over 80% of the worker host IDs on {{ $labels.machine }} are reserved, and reservations of removed workers remain. Retire them with idr-kubernetes-ids retire.";
          };
          KubernetesIdsExhausted = {
            expr = ''max by (machine) (idr_kubernetes_ids_available{kind="uid"} < on (machine) idr_kubernetes_ids_default_worker) and on (machine) count by (machine) (idr_kubernetes_ids_unused_seconds > 0) > 0'';
            for = "1h";
            labels.severity = "critical";
            annotations.summary = "{{ $labels.machine }} cannot reserve IDs for another default worker, but reservations of removed workers remain. Retire them with idr-kubernetes-ids retire.";
          };
          KubernetesIdsConflict = {
            expr = "max by (machine, unit) (idr_kubernetes_ids_conflict) > 0";
            labels.severity = "critical";
            annotations.summary = "The ID reservation of worker {{ $labels.unit }} on {{ $labels.machine }} overlaps another user's range. The worker cannot start.";
          };
        };
      };
    })
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && keepIds) {
        ${persist}.directories = [
          {
            directory = idState;
            user = "root";
            group = "root";
            mode = "0700";
          }
        ];
      };
    })
    (lib.optionalAttrs (options.environment ? persistence) (let
      states = map (w: w.state) (lib.filter (w: !w.mapped) declared);
    in
      lib.mkIf ((config.idr.preset.impermanence.enable or false) && states != []) {
        # A new bind mount must not hide the enrollment directories made
        # by tmpfiles when adding a worker to a running machine.
        systemd.services.systemd-tmpfiles-resetup.unitConfig.RequiresMountsFor = states;
        environment.persistence.${persist}.directories =
          map (directory: {
            inherit directory;
            user = "root";
            group = "root";
            mode = "0711";
          })
          states;
      }))
    {
      assertions =
        lib.concatMap ({
          unit,
          service,
          ...
        }: let
          inherit (service.services) kubelet cilium containerd;
          actual = s: config.systemd.services.${s.systemd.unitName};
        in [
          {
            assertion = lib.all (s:
              (actual s).enable
              && (actual s).serviceConfig.Slice == "${service.idr.slice.name}.slice"
              && ((actual s).serviceConfig.NetworkNamespacePath or null) == ((actual kubelet).serviceConfig.NetworkNamespacePath or null)) [containerd kubelet cilium];
            message = "Keep all children of Kubernetes worker ${unit} active in the same worker slice and transport namespace.";
          }
          {
            assertion =
              service.idr.kubernetes-node.isolation
              == "host"
              || !containerd.idr.containerd.nixSnapshotter.enable
              || (config.fileSystems."/nix/store".fsType or null) != "overlay";
            message = "Kubernetes worker ${unit} maps the IDs of /nix/store for its shared-store images, which Linux refuses for an overlay file system. Put the store on a file system that supports ID-mapped mounts, such as ext4.";
          }
        ])
        workers;
    }
  ];
}
