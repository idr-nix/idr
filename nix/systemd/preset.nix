top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) serviceUnitName concatMapServices;
  global = config.idr.systemd.preset.enable;
  serviceOptions = parent: {
    name,
    config,
    options,
    ...
  }: let
    preset = config.idr.preset;
    slice = config.idr.slice;
    prefix =
      if parent == null
      then "system"
      else parent.name;
    # Dashes encode hierarchy, including when a service name contains one.
    component = utils.escapeSystemdPath name;
  in {
    options.idr = {
      preset = {
        enable = mkOption {
          type = types.bool;
          default = global;
          defaultText = lib.literalExpression "config.idr.systemd.preset.enable";
          description = "Apply the IDR service preset to the main unit and its helpers.";
        };
        units = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.enable = mkOption {
              type = types.bool;
              default = true;
              description = "Apply the service preset to this helper when enabled on the service.";
            };
          });
          description = "Per-helper exceptions to the service preset, by relative unit name.";
        };
      };
      slice = {
        enable = mkOption {
          type = types.bool;
          default =
            if parent == null
            then preset.enable
            else parent.enable;
          defaultText = lib.literalMD "The parent service's setting, or the service preset for top-level services.";
          description = "Group the service units in a systemd slice.";
        };
        name = mkOption {
          type = types.nonEmptyStr;
          default =
            if name == ""
            then prefix
            else "${prefix}-${component}";
          defaultText = lib.literalMD "The service's escaped name under its parent's slice or system.slice.";
          description = "Full systemd slice name without the .slice suffix. Use the same name to share a slice.";
        };
        settings = mkOption {
          type = types.attrsOf types.anything;
          default = {};
          description = "Native systemd slice settings merged with all other enabled declarations of this slice.";
        };
        # Forward definitions with their original per-setting override priorities.
        definitions = mkOption {
          type = types.raw;
          internal = true;
          default = options.idr.slice.settings.definitions;
          description = "Contributions to systemd.slices.";
        };
      };
    };
    options.services = services slice;
    config.assertions = [
      {
        assertion =
          !slice.enable
          || (builtins.stringLength slice.name
            <= 249
            && builtins.match "([a-zA-Z0-9_.:\\\\]+-)*[a-zA-Z0-9_.:\\\\]+" slice.name != null
            && !lib.hasSuffix ".slice" slice.name);
        message = "idr.slice.name must be a systemd slice name without the .slice suffix (got ${slice.name}).";
      }
    ];
  };
  services = parent:
    mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(serviceOptions parent)];
      });
    };
  hardening = settings: let
    ambient = lib.toList (settings.AmbientCapabilities or []);
  in
    lib.mapAttrs (_: lib.mkDefault) {
      DynamicUser = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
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
      LockPersonality = true;
      RestrictRealtime = true;
      UMask = "0077";
      PrivateDevices = true;
      DevicePolicy = "closed";
      RestrictNamespaces = true;
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      SystemCallFilter = import ./service-syscalls.nix;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
      MemoryDenyWriteExecute = true;
      PrivateIPC = true;
      TemporaryFileSystem = ["/dev/shm:rw,nosuid,nodev,noexec,mode=1777"];
    }
    // {
      # Start empty, then add application grants before network confinement
      # subtracts capabilities. A plain mkDefault would lose to its mkAfter.
      CapabilityBoundingSet = lib.mkBefore ([""] ++ ambient);
    };
  units = name: service: let
    inherit (service.idr) preset slice;
  in
    lib.mapAttrsToList (helper: _: {
      name = serviceUnitName name helper;
      value = {config, ...}: let
        included = preset.units.${helper}.enable or true;
      in {
        serviceConfig = lib.mkMerge [
          (lib.mkIf (included && preset.enable) (hardening config.serviceConfig))
          (lib.mkIf (included && slice.enable) {Slice = lib.mkDefault "${slice.name}.slice";})
        ];
      };
    })
    service.systemd.services;
  definitions = lib.listToAttrs (lib.reverseList (concatMapServices units config.system.services));
  # NixOS reloads or skips these units on switch. A running process keeps
  # its old cgroup even after systemd rereads the Slice setting.
  placement = lib.concatMap (unit: let
    definition = config.systemd.services.${unit};
  in
    lib.optional (definition.enable && (definition.reloadIfChanged || !definition.restartIfChanged)) {
      name = "${unit}.service";
      slice = definition.serviceConfig.Slice or "system.slice";
    }) (lib.attrNames definitions);
  slices = _: service: let
    inherit (service.idr) slice;
  in
    lib.optional slice.enable {
      ${slice.name}.sliceConfig = lib.mkMerge slice.definitions;
    };
in {
  options.idr.systemd.preset.enable = lib.mkEnableOption "the service preset by default for all modular services, including nested services";
  options.system.services = services null;
  config.systemd = {
    services =
      definitions
      // lib.optionalAttrs (definitions != {}) {
        idr-service-slices = {
          description = "Move active services to their configured slices";
          # Only migrate after the switch has restarted changed services.
          # A move may need a mesh turn, or a token from an updated issuer.
          wantedBy = lib.optional (placement != []) "multi-user.target";
          after = ["idr-shared-mounts-apply.service" "idr-network-prepare.service"];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = pkgs.writers.writeNu "idr-service-slices" ''
              let placements = open ${pkgs.writeText "service-slices.json" (builtins.toJSON placement)}
              for unit in $placements {
                let path = (^systemctl show --value -p ControlGroup $unit.name | str trim)
                if $path != "" and ($path | path dirname | path basename) != $unit.slice {
                  ^systemctl try-restart $unit.name
                }
              }
            '';
          };
        };
      };
    slices = lib.mkMerge (concatMapServices slices config.system.services);
  };
}
