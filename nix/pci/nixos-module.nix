top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (top.idr-lib) concatMapServices serviceUnitName;
  cfg = config.idr.pci;
  devices = cfg.devices;
  tools = [pkgs.acl pkgs.kmod pkgs.systemd top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-shared-mounts];
  pkg = pkgs.callPackage ./program {};
  exe = lib.getExe pkg;
  ctl = "idr-pci-apply.service";
  declarations = concatMapServices (name: service: let
    pci = service.idr.pci;
  in
    lib.optional (pci.devices != {}) {
      inherit name pci;
      helpers = lib.attrNames service.systemd.services;
      members = [""] ++ pci.units;
      keys = lib.attrNames pci.devices;
    })
  config.system.services;
  claimsFor = d: let
    slice = d.pci.scope == "slice";
    units = map (serviceUnitName d.name) d.members;
    placed = unit: config.systemd.services.${unit}.serviceConfig.Slice or "system.slice";
    owner =
      if d.pci.owner != null
      then d.pci.owner
      else if slice
      then lib.removeSuffix ".slice" (placed d.name)
      else d.name;
  in
    map (unit: {
      inherit unit owner slice;
      inherit (d.pci) vfioMknod;
      parent = d.name;
      inherit (d) keys;
      target =
        if slice
        then placed unit
        else "${unit}.service";
      private = lib.elem (config.systemd.services.${unit}.serviceConfig.PrivateDevices or false) [true "yes" "true" "1"];
      filtered = let
        settings = config.systemd.services.${unit}.serviceConfig;
      in
        settings ? DeviceAllow || settings ? DevicePolicy || settings ? ProtectClock;
      enabled = config.systemd.services.${d.name}.enable && config.systemd.services.${unit}.enable;
    })
    units;
  declared =
    lib.concatMap claimsFor declarations
    ++ lib.mapAttrsToList (unit: keys: {
      inherit unit keys;
      owner = unit;
      target = "${unit}.service";
      private = false;
      filtered = true;
      vfioMknod = false;
      slice = false;
      enabled = config.systemd.services.${unit}.enable;
    })
    cfg.consumers;
  active = lib.filter (c: c.enabled) declared;
  participants = key: lib.filter (c: lib.elem key c.keys) active;
  owners = key: lib.unique (map (c: c.owner) (participants key));
  ownerOf = key: lib.head ((owners key) ++ [""]);
  plan = lib.mapAttrs (key: device: let
    owner = ownerOf key;
    # Group names must be known before systemd services are evaluated.
    # The active subset and the resolved slice depend on users.groups.
    declaredUnits = map (c: c.unit) (lib.filter (c: lib.elem key c.keys) declared);
    gid = "idr-pci-" + builtins.substring 0 20 (builtins.hashString "sha256" (builtins.toJSON [declaredUnits device.address]));
  in
    device
    // {
      inherit owner gid;
      driver =
        if device.driver == "host"
        then "Host"
        else "VFIO";
      onChange = lib.toUpper device.onChange;
      onLoss = lib.toUpper device.onLoss;
      consumers = map (c:
        {inherit (c) unit target private filtered;}
        // lib.optionalAttrs (c.vfioMknod && device.driver == "vfio-pci") {vfioMknod = true;})
      (participants key);
    })
  devices;
  inventory = pkgs.writeText "idr-pci.json" (builtins.toJSON {
    version = 1;
    state = plan;
  });
  functions = lib.concatMap (d: [d.address] ++ d.bindOnlyDevices) (lib.attrValues devices);
  vfio = lib.any (d: d.driver == "vfio-pci") (lib.attrValues devices);
  eligible = name: !lib.elem name ["." ".."] && builtins.match "[a-zA-Z0-9_.:@-]+" name != null;
  validOwner = name: eligible (lib.replaceStrings ["\\x2d"] ["-"] name);
  node = path:
    builtins.match "/dev/[a-zA-Z0-9_.:+/-]+" path
    != null
    && lib.all (c: c != "." && c != "..") (lib.splitString "/" path);
  # A lower-level device allow list cannot widen the parent's policy.
  sliceUnits = lib.filter (c: lib.hasSuffix ".slice" c.target) active;
  below = slice: child: child == slice || lib.hasPrefix ((lib.removeSuffix ".slice" slice) + "-") child;
  placement = c: config.systemd.services.${c.unit}.serviceConfig.Slice or "system.slice";
  restricted = lib.filterAttrs (_: s: let
    policy = s.sliceConfig.DevicePolicy or "auto";
  in
    lib.elem policy ["closed" "strict"] && (s.sliceConfig.DeviceAllow or []) == [])
  config.systemd.slices;
  parents = c:
    lib.filter (slice: below slice (placement c)) (lib.unique (
      map (other: other.target) sliceUnits ++ map (name: "${name}.slice") (lib.attrNames restricted)
    ));
  permits = parent: key: let
    d = devices.${key};
  in
    (d.driver == "host" && d.deviceNodes == {})
    || lib.any (other: other.target == parent && lib.elem key other.keys) sliceUnits;
  # A slice grant also affects workers of other services placed below it.
  grants = lib.optionalAttrs (active != []) (lib.listToAttrs (concatMapServices (name: service:
    lib.mapAttrsToList (helper: _: let
      unit = serviceUnitName name helper;
      placed = config.systemd.services.${unit}.serviceConfig.Slice or "system.slice";
    in
      lib.nameValuePair unit (lib.filter (c: c.unit == unit || (c.slice && below c.target placed)) active))
    service.systemd.services)
  config.system.services));
  triggers = lib.mapAttrs (_: cs:
    map (c:
      builtins.toJSON ({
          inherit (c) owner target;
          devices = lib.getAttrs c.keys devices;
        }
        // lib.optionalAttrs (c.vfioMknod && lib.any (key: devices.${key}.driver == "vfio-pci") c.keys) {vfioMknod = true;}))
    cs)
  grants;
  provision = c: {
    name = c.unit;
    value = {...}:
      lib.mkIf c.enabled {
        wants = [ctl];
        after = [ctl];
        unitConfig =
          if lib.any (key: devices.${key}.required) c.keys
          then {AssertPathExists = ["/run/idr-pci/ready/${c.unit}"];}
          else {
            # A local VM has none of the devices and skips the reconciliation.
            # Two assertions with | would form one alternative with the unit's own.
            AssertPathExistsGlob = ["/run/{idr-pci/ready/${c.unit},credentials/@system/idr.workspace-id}"];
          };
        serviceConfig.DevicePolicy = lib.mkIf (!c.slice) (lib.mkDefault "closed");
      };
  };
  event = "/run/idr-pci/event";
  # As a directory, one process can also create its parent for events that
  # precede the first service. Those would otherwise fail or be missed.
  mark = ''RUN+="${pkgs.coreutils}/bin/mkdir -p ${event}"'';
  sandbox = loadsModules:
    top.idr-lib.hardening.service {
      DynamicUser = false;
      PrivateNetwork = true;
      RestrictAddressFamilies = ["AF_UNIX"];
      # A process hidden from the search for open devices would count as
      # having released them. It needs every process with its host cgroup.
      ProtectProc = "default";
      ProtectControlGroups = true;
      # Grants change the host's own device nodes, which hotplug replaces.
      # This needs no access to the devices, so DevicePolicy stays closed.
      PrivateDevices = false;
      ProtectKernelModules = !loadsModules;
      CapabilityBoundingSet =
        [
          "CAP_CHOWN"
          # Lists the file descriptors of other users' processes.
          "CAP_DAC_OVERRIDE"
          "CAP_FOWNER"
          "CAP_SYS_PTRACE"
        ]
        ++ lib.optional loadsModules "CAP_SYS_MODULE";
      SystemCallFilter =
        top.idr-lib.hardening.systemCallFilter
        ++ ["@chown"]
        ++ lib.optionals loadsModules ["init_module" "finit_module"];
      # Unprivileged users can read the drop-ins.
      UMask = "0022";
      RuntimeDirectory = "idr-pci";
      RuntimeDirectoryPreserve = true;
      # A function's directory can be below any host bridge, appear after the
      # start, or belong to an earlier configuration. Nothing on the PCI bus
      # is below the two read-only directories of /sys/devices.
      ReadWritePaths = ["/run/systemd/system" "-/sys/bus/pci/drivers" "-/sys/bus/pci/drivers_probe" "-/sys/devices"];
      # systemd can leave a separate /run writable despite ProtectSystem=strict.
      ReadOnlyPaths = ["/run" "-/sys/devices/system" "-/sys/devices/virtual"];
    };
  run = mode: {
    serviceConfig =
      sandbox vfio
      // {
        Type = "oneshot";
        ExecStart = "${exe} ${mode} /etc/idr-pci.json";
        TimeoutStartSec = 90;
      };
    path = tools;
    unitConfig.ConditionCredential = "!idr.workspace-id";
  };
in {
  key = toString ./nixos-module.nix;
  imports = [top.self.modules.nixos.private-groups];
  options = import ./options.nix {inherit lib;};
  config = lib.mkMerge [
    {
      idr.pci.devices = lib.mkMerge (map (d: lib.mapAttrs (_: m: {...}: {imports = [m];}) d.pci.devices) declarations);
      idr.pci.drainTriggers = triggers;
      assertions =
        [
          {
            assertion = lib.length functions == lib.length (lib.unique functions);
            message = "idr.pci: declare each PCI address only once, including bindOnlyDevices. Share a named device with one owner.";
          }
        ]
        ++ lib.mapAttrsToList (key: d: {
          assertion =
            eligible key
            && lib.length (owners key) <= 1
            && lib.all node (lib.attrNames d.deviceNodes)
            && (
              if d.driver == "host"
              then d.bindOnlyDevices == []
              else d.deviceNodes == {} && !d.managePermissions
            );
          message = "idr.pci.devices.${key}: use a simple name, one owner, /dev paths for host drivers and bindOnlyDevices only for VFIO.";
        })
        devices
        ++ map (d: {
          assertion = lib.all (helper: lib.elem helper d.helpers) d.members && lib.length (lib.unique d.members) == lib.length d.members;
          message = "idr.pci of ${d.name} requires a main service and distinct, declared helpers.";
        })
        declarations
        ++ lib.concatMap (c: let
          settings = config.systemd.services.${c.unit}.serviceConfig;
          reload = lib.any (key: devices.${key}.onChange == "reload") c.keys;
        in [
          {
            assertion = !reload || settings ? ExecReload || settings.Type or "" == "notify-reload";
            message = "idr.pci: ${c.unit} requests reload but has no reload operation.";
          }
          {
            assertion =
              eligible c.unit
              && validOwner c.owner
              && lib.all (key: devices ? ${key}) c.keys
              && (!c.slice || (lib.hasSuffix ".slice" c.target && validOwner c.target && c.target == (config.systemd.services.${c.parent}.serviceConfig.Slice or "system.slice")))
              && !(lib.elem c.target ["system.slice" "-.slice" "user.slice" "machine.slice"])
              && lib.all (parent: lib.all (permits parent) c.keys) (parents c);
            message = "idr.pci of ${c.unit}: check owner, unit and devices. Slice claims need a dedicated slice, and constrained ancestors must allow the devices.";
          }
        ])
        active;
    }
    (lib.mkIf (devices != {}) {
      environment.etc."idr-pci.json".source = inventory;
      idr.privateGroups = lib.mapAttrsToList (key: d: {
        name = d.gid;
        owner = "PCI device ${key}";
      }) (lib.filterAttrs (_: d: d.driver == "VFIO" || d.managePermissions) plan);
      boot.kernelModules = lib.optionals vfio ["vfio" "vfio_iommu_type1" "vfio_pci"];
      boot.kernelParams = lib.optionals (vfio && pkgs.stdenv.hostPlatform.isx86) ["intel_iommu=on" "amd_iommu=on" "iommu=pt"];
      boot.initrd.availableKernelModules = lib.optionals vfio ["vfio" "vfio_iommu_type1" "vfio_pci"];
      boot.initrd.systemd.storePaths = lib.optionals (config.boot.initrd.enable && vfio) [pkg inventory];
      boot.initrd.systemd.services.idr-pci-reserve = lib.mkIf (config.boot.initrd.enable && vfio) {
        description = "Reserve verified PCI groups before host driver probing";
        wantedBy = ["initrd.target"];
        before = ["systemd-modules-load.service" "systemd-udev-trigger.service"];
        unitConfig.DefaultDependencies = false;
        unitConfig.ConditionCredential = "!idr.workspace-id";
        serviceConfig.Type = "oneshot";
        serviceConfig.ExecStart = "${exe} reserve ${inventory}";
      };
      system.preSwitchChecks.idr-pci = ''
        if [ "$2" != boot ] && [ ! -e /run/credentials/@system/idr.workspace-id ]; then
          ${exe} preflight ${inventory}
        fi
      '';
      systemd.slices = lib.mkMerge (map (c: {
          ${lib.removeSuffix ".slice" c.target}.sliceConfig.DevicePolicy = lib.mkDefault "closed";
        })
        sliceUnits);
      systemd.services =
        lib.listToAttrs (map provision declared)
        // {
          idr-pci-apply = lib.recursiveUpdate (run "apply") {
            description = "Prepare PCI assignments and access rules";
            wantedBy = ["multi-user.target"];
            requiredBy = ["sysinit-reactivation.target"];
            before = ["sysinit-reactivation.target"];
            after = ["systemd-modules-load.service" "systemd-udev-trigger.service" "systemd-sysusers.service"];
            partOf = ["sysinit-reactivation.target"];
            serviceConfig.RemainAfterExit = true;
            stopIfChanged = false;
          };
          idr-pci-retire = {
            description = "Return PCI functions to the host when removing all assignments";
            wantedBy = ["multi-user.target"];
            before = [ctl];
            restartIfChanged = false;
            path = tools;
            serviceConfig =
              sandbox false
              // {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.coreutils}/bin/true";
                ExecStop = "${exe} retire";
              };
          };
          idr-pci-reconcile = lib.recursiveUpdate (run "reconcile") {
            description = "Reconcile PCI device changes";
            unitConfig.StartLimitIntervalSec = 0;
            after = [ctl];
          };
        };
      systemd.timers.idr-pci-retry.timerConfig = {
        OnActiveSec = "15min";
        OnUnitActiveSec = "15min";
        Unit = "idr-pci-reconcile.service";
      };
      services.udev.extraRules =
        ''
          SUBSYSTEM=="pci", ACTION=="add|bind|unbind|remove|change", ${mark}
          SUBSYSTEM=="vfio|vfio-dev", ACTION=="add|remove", ${mark}
        ''
        + lib.concatMapStrings (addr: ''
          KERNELS=="${addr}", ACTION=="add|remove", ${mark}
        '') (map (d: d.address) (lib.filter (d: d.deviceNodes != {}) (lib.attrValues devices)));
      systemd.paths.idr-pci-reconcile = {
        unitConfig.ConditionCredential = "!idr.workspace-id";
        wantedBy = ["multi-user.target"];
        pathConfig.TriggerLimitIntervalSec = 0;
        pathConfig.PathExists = event;
      };
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (devices != {}) {
      systemd.services = lib.genAttrs ["idr-pci-apply" "idr-pci-reconcile"] (_: {
        serviceConfig = lib.mkIf config.idr.telemetry.collecting {ExecStopPost = "-${exe} report %N";};
      });
      idr.telemetry.sources.pci = {
        units = ["idr-pci-apply.service" "idr-pci-reconcile.service" "idr-pci-retire.service"];
        metrics.devices = {
          format = "prometheus";
          file = "/run/idr-pci/devices.prom";
        };
        alerts = lib.mkIf config.idr.telemetry.collecting {
          idr-pci.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix {inherit lib;});
        };
      };
    }))
  ];
}
