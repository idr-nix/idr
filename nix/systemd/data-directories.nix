# Bind each configured data directory's data subdirectory onto the
# systemd state directory of the same logical name.
#
# The parent itself stays root's, mode 0700, as /var/lib/private is: systemd
# hands a DynamicUser's state directory to `nobody` where file systems map IDs,
# and to a UID that a later unit may get otherwise. A oneshot sets that before
# the bind, which systemd orders after the mounts that hold its source and
# which creates a missing one. When a unit starts, systemd gives its state
# directory, mount point or not, the unit's user and StateDirectoryMode.
#
# The bind is a host mount unit rather than a fileSystems entry: NixOS test VMs
# replace fileSystems, and a failing bind fails only the services that need
# it, not local-fs.target. systemd adds no dependency on
# /var/lib/private/<name>, so the units that keep their state there require
# the bind themselves; naming the source there too restarts them, after the bind,
# when it changes. Removing a mapping stops the bind before activation, and with
# it those units, which start again afterwards.
top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  machine = config;
  dash = top.idr-lib.serviceUnitName;

  storage = import ./storage.nix {inherit top lib config;};
  inherit (storage) within path;
  escapeSpecifiers = storage.escape;
  mountPath = storage.unitPath;

  serviceModule = prefix: {name, ...}: {
    _class = "service";
    options.idr = {
      dataDirs = mkOption {
        default = {};
        description = "Host storage for the service's named state directories. Unmapped directories keep their ordinary systemd storage.";
        type = types.attrsOf (types.submodule {
          options =
            storage.requirements
            // {
              path = mkOption {
                type = path;
                description = ''
                  Dedicated host directory, owned by root with mode 0700. Its
                  data subdirectory is created if missing and bind-mounted
                  onto the corresponding state directory.
                '';
              };
            };
        });
      };
      stateDirectories = mkOption {
        type = types.attrsOf path;
        default = {};
        description = ''
          Host paths of the service's systemd StateDirectory entries, keyed
          by the names available in idr.dataDirs. Use /var/lib/private/<name>
          with DynamicUser and /var/lib/<name> otherwise.
        '';
      };
    };
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(serviceModule (dash prefix name))];
      });
    };
  };

  inherit (storage) placed mounted byUnit keeps;
  guard = entry: "idr-data-directory@${utils.escapeSystemdPath entry.dataDir}";
  checkMount = entry: lib.mkIf (entry.deps.mounts != []) (map escapeSpecifiers entry.deps.mounts);

  paths = lib.concatMap (entry: map (path: {inherit path entry;}) [entry.dataDir entry.stateDirectory]) mounted;
  overlaps = lib.concatLists (lib.imap0 (index: one:
    lib.concatMap (other:
      lib.optional (within one.path other.path || within other.path one.path)
      "${one.path} of service ${one.entry.unit} and ${other.path} of service ${other.entry.unit}")
    (lib.drop (index + 1) paths))
  paths);
in {
  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(serviceModule "")];
    });
  };

  config = {
    systemd.mounts =
      map (entry: let
        providers = entry.deps.units;
        late = providers != [];
      in {
        what = escapeSpecifiers (storage.dataSource entry.dataDir);
        where = entry.stateDirectory;
        # Keep the literal path for the mount unit's name.
        mountConfig.Where = lib.mkForce (escapeSpecifiers entry.stateDirectory);
        type = "none";
        options = "bind";
        requires = ["${guard entry}.service"] ++ providers;
        after = ["${guard entry}.service"] ++ providers;
        partOf = providers;
        # Storage services start after sysinit.target. Early local mounts
        # must finish before sysinit.target, which would introduce a cycle.
        unitConfig.DefaultDependencies = lib.mkIf late false;
        unitConfig.StopWhenUnneeded = lib.mkIf late true;
        conflicts = lib.optional late "umount.target";
        before = lib.optional late "umount.target";
        unitConfig.AssertPathIsMountPoint = checkMount entry;
        wantedBy = lib.optional (!late) "local-fs.target";
      })
      mounted;

    systemd.services =
      lib.optionalAttrs (mounted != []) {
        "idr-data-directory@" = {
          description = "Data directory %f";
          unitConfig = {
            DefaultDependencies = false;
            RequiresMountsFor = "%f";
          };
          conflicts = ["umount.target"];
          before = ["umount.target"];
          # ZFS can mount the source itself during boot, in which case
          # RequiresMountsFor has no declared mount to pull in.
          after = lib.optional (machine.boot.zfs.enabled && !machine.boot.isContainer) "zfs-mount.service";
          # A package update to this oneshot must not restart its mounts and
          # all the workloads that require them.
          restartIfChanged = false;
          # The directory can be anywhere, also where a filesystem sandbox
          # would hide it or make it read-only.
          serviceConfig = top.idr-lib.hardening.hostMounts {
            Type = "oneshot";
            # The directory and its ancestors can belong to other users. chmod
            # needs no CAP_FOWNER, as chown has made root the owner by then.
            CapabilityBoundingSet = ["CAP_CHOWN" "CAP_DAC_OVERRIDE"];
            RestrictAddressFamilies = "none";
            RestrictNamespaces = true;
            SystemCallFilter = top.idr-lib.hardening.systemCallFilter ++ ["~@network-io" "~@resources" "@chown"];
            ExecStart = [
              # With fewer than five digits, coreutils would keep a setgid bit,
              # and RestrictSUIDSGID refuses a chmod that includes one.
              "${pkgs.coreutils}/bin/mkdir --parents --mode=00700 %f"
              # The plus signs skip the lookup of user and group names, which
              # could contact a name service that has not started yet.
              "${pkgs.coreutils}/bin/chown +0:+0 %f"
              "${pkgs.coreutils}/bin/chmod 00700 %f"
            ];
          };
        };
      }
      // lib.listToAttrs (map (entry:
        lib.nameValuePair (guard entry) {
          overrideStrategy = "asDropin";
          requires = entry.deps.units;
          after = entry.deps.units;
          unitConfig.AssertPathIsMountPoint = checkMount entry;
        })
      (lib.filter (entry: entry.deps.mounts != []) mounted))
      // lib.mapAttrs (_: entries: {config, ...}: let
        used = lib.filter (entry: keeps entry config) entries;
        mounts = lib.unique (lib.concatMap (entry: entry.deps.mounts) used);
      in {
        unitConfig = lib.mkIf (used != []) {
          RequiresMountsFor = lib.concatMap (entry: map mountPath [entry.stateDirectory entry.dataDir]) used;
          AssertPathIsMountPoint = lib.mkIf (mounts != []) (map escapeSpecifiers mounts);
        };
      })
      byUnit;

    idr.systemd.mountConsumers = lib.mapAttrs (unit: entries:
      lib.concatMap (entry: entry.deps.units)
      (lib.filter (entry: keeps entry machine.systemd.services.${unit}) entries)) (lib.filterAttrs (_: entries: lib.any (entry: entry.deps.units != []) entries) byUnit);

    assertions =
      map (entry: {
        assertion = entry.stateDirectory != null;
        message = "idr.dataDirs.${entry.name} of service ${entry.unit}: its module names no state directory to mount it on.";
      })
      placed
      ++ lib.concatMap (entry: entry.deps.checks "idr.dataDirs.${entry.name} of service ${entry.unit}" entry.allowExternalMount) mounted
      ++ map (entry: {
        assertion = lib.any (unit: machine.systemd.services ? ${unit} && keeps entry machine.systemd.services.${unit}) entry.units;
        message = "idr.dataDirs.${entry.name} of service ${entry.unit}: none of its units keeps its state in ${entry.stateDirectory}, its idr.stateDirectories.${entry.name}.";
      })
      mounted
      ++ map (entry: {
        assertion =
          !(lib.any (fileSystem: fileSystem.mountPoint == entry.stateDirectory) (lib.attrValues machine.fileSystems))
          && lib.length (lib.filter (mount: mount.where == entry.stateDirectory) machine.systemd.mounts) == 1;
        message = "idr.dataDirs.${entry.name} of service ${entry.unit}: something else mounts ${entry.stateDirectory} too.";
      })
      mounted
      ++ [
        {
          assertion = overlaps == [];
          message = "idr.dataDirs: data and state directories must neither be shared nor lie inside one another: ${lib.concatStringsSep "; " overlaps}.";
        }
      ];
  };
}
