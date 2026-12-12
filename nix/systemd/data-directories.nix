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

  # In normal form, so that paths compare as text, and nowhere in the store,
  # which externalPath allows when a path names no store object. The NixOS
  # unit-name escaper handles printable ASCII. systemd expands dollar signs
  # in mount arguments after using the same paths to create directories.
  normal = path:
    builtins.match "[ -~]+" (toString path)
    != null
    && !(lib.hasInfix "$" (toString path))
    && lib.all (part: part != "" && part != "." && part != "..") (lib.tail (lib.splitString "/" (toString path)))
    && !(lib.hasPrefix "${builtins.storeDir}/" "${toString path}/");
  path =
    types.addCheck types.externalPath normal
    // {description = "absolute path in printable ASCII outside the Nix store, without dollar signs, `.`, `..`, empty components or a trailing slash";};

  escapeSpecifiers = lib.replaceStrings ["%"] ["%%"];
  mountPath = path: ''"${lib.escape ["\\" "\""] (escapeSpecifiers path)}"'';

  serviceModule = prefix: {name, ...}: {
    _class = "service";
    options.idr = {
      dataDirs = mkOption {
        default = {};
        description = "Host storage for the service's named state directories. Unmapped directories keep their ordinary systemd storage.";
        type = types.attrsOf (types.submodule {
          options = {
            path = mkOption {
              type = path;
              description = ''
                Dedicated host directory, owned by root with mode 0700. Its
                data subdirectory is created if missing and bind-mounted
                onto the corresponding state directory.
              '';
            };
            mount = mkOption {
              type = types.nullOr (types.either (types.enum [true]) path);
              default = null;
              description = ''
                Require this filesystem before preparing the directory.
                Use true for a mount at the directory itself or the absolute
                mount point of a containing filesystem, including native ZFS.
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

  # Services with a data directory, nested ones included, with their units.
  placed = top.idr-lib.concatMapServices (unit: service:
    lib.mapAttrsToList (name: directory: {
      inherit unit name;
      dataDir = directory.path;
      stateDirectory = service.idr.stateDirectories.${name} or null;
      expectedMount =
        if directory.mount == true
        then directory.path
        else directory.mount;
      units = map (dash unit) (lib.attrNames service.systemd.services);
    })
    service.idr.dataDirs)
  machine.system.services;
  mounted = lib.filter (entry: entry.stateDirectory != null) placed;
  byUnit = lib.zipAttrs (map (entry: lib.genAttrs entry.units (_: entry)) mounted);
  guard = entry: "idr-data-directory@${utils.escapeSystemdPath entry.dataDir}";
  checkMount = entry: lib.mkIf (entry.expectedMount != null) (escapeSpecifiers entry.expectedMount);

  # The host paths of a unit's state directories.
  statePaths = unit: let
    service = unit.serviceConfig;
    base =
      if lib.elem (service.DynamicUser or false) [true "yes"]
      then "/var/lib/private"
      else "/var/lib";
    entries = lib.filter (entry: entry != "") (lib.concatMap (lib.splitString " ") (lib.toList (service.StateDirectory or [])));
  in
    map (entry: "${base}/${lib.head (lib.splitString ":" entry)}") entries;
  keeps = entry: unit: lib.elem entry.stateDirectory (statePaths unit);

  within = outer: inner: outer == inner || lib.hasPrefix "${outer}/" inner;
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
      map (entry: {
        what = escapeSpecifiers "${entry.dataDir}/data";
        where = entry.stateDirectory;
        # Keep the literal path for the mount unit's name.
        mountConfig.Where = lib.mkForce (escapeSpecifiers entry.stateDirectory);
        type = "none";
        options = "bind";
        requires = ["${guard entry}.service"];
        after = ["${guard entry}.service"];
        unitConfig.AssertPathIsMountPoint = checkMount entry;
        wantedBy = ["local-fs.target"];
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
          serviceConfig = {
            Type = "oneshot";
            ExecStart = [
              "${pkgs.coreutils}/bin/mkdir --parents --mode=0700 %f"
              "${pkgs.coreutils}/bin/chown root:root %f"
              "${pkgs.coreutils}/bin/chmod 0700 %f"
            ];
          };
        };
      }
      // lib.listToAttrs (map (entry:
        lib.nameValuePair (guard entry) {
          overrideStrategy = "asDropin";
          unitConfig.AssertPathIsMountPoint = checkMount entry;
        })
      (lib.filter (entry: entry.expectedMount != null) mounted))
      // lib.mapAttrs (_: entries: {config, ...}: let
        used = lib.filter (entry: keeps entry config) entries;
        mounts = lib.unique (lib.filter (point: point != null) (map (entry: entry.expectedMount) used));
      in {
        unitConfig = lib.mkIf (used != []) {
          RequiresMountsFor = lib.concatMap (entry: map mountPath [entry.stateDirectory entry.dataDir]) used;
          AssertPathIsMountPoint = lib.mkIf (mounts != []) (map escapeSpecifiers mounts);
        };
      })
      byUnit;

    assertions =
      map (entry: {
        assertion = entry.stateDirectory != null;
        message = "idr.dataDirs.${entry.name} of service ${entry.unit}: its module names no state directory to mount it on.";
      })
      placed
      ++ map (entry: {
        assertion = entry.expectedMount == null || within entry.expectedMount entry.dataDir;
        message = "idr.dataDirs.${entry.name}.mount of service ${entry.unit} must be its path or an ancestor.";
      })
      mounted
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
