top: moduleArgs @ {
  config,
  options,
  pkgs,
  lib,
  utils,
  ...
}: let
  cfg = config.idr.preset;
  mounts = lib.mapAttrs' (_: fs: lib.nameValuePair fs.mountPoint fs) config.fileSystems;
  root = mounts."/" or {};
  rootDevice = root.device or null;
  rootSubvolume = cfg.impermanence.rootSubvolume;
  outsideRoot = outside false;
  outside = bound: mountpoint: let
    filesystem = mounts.${mountpoint} or {};
    flags = lib.concatMap (lib.splitString ",") (filesystem.options or []);
    subvolumes = map (lib.removePrefix "subvol=") (builtins.filter (lib.hasPrefix "subvol=") flags);
    # A bind mount lies on what holds its source: the deepest mount above it,
    # the last of the sorted names, which the initrd must have mounted.
    backing = lib.last (["/"] ++ lib.filter (mount: mount != mountpoint && lib.hasPrefix "${mount}/" "${filesystem.device}/") (lib.attrNames mounts));
  in
    mountpoint
    != "/"
    && (filesystem.device or null) != null
    && (
      if lib.any (flag: builtins.elem flag ["bind" "rbind"]) flags
      then utils.fsNeededForBoot mounts.${backing} && outside true backing
      else
        filesystem.device
        != rootDevice
        || (
          rootSubvolume
          != null
          && filesystem.fsType == "btrfs"
          # Btrfs takes the last of several, so each must be outside.
          && subvolumes != []
          && lib.all (subvolume: let
            name = lib.removePrefix "/" subvolume;
          in
            # The top level holds the root subvolume, where a bind can lead.
            name != rootSubvolume && !(lib.hasPrefix "${rootSubvolume}/" name) && !(bound && name == ""))
          subvolumes
        )
    );
in {
  key = toString ./impermanence.nix;

  options.idr.preset.impermanence = {
    enable = lib.mkOption {
      description = ''
        It works when using from start, for example when installing system via nixos-anywhere,
          and in consequent deployments.

        Can be integrated to existing systems too, but in that case you need to manually (1) copy files to `persistDir`,
          (2) deploy via `nixos-rebuild boot`, (3) reboot.
      '';
      type = lib.types.bool;
      default = cfg.impermanence.rootDataset != null || rootSubvolume != null;
    };
    persistDir = lib.mkOption {
      description = ''
        Directory where persistent files and directories are stored across reboots.
      '';
      type = lib.types.path;
      default = "/persist";
    };
    rootDataset = lib.mkOption {
      description = ''
        ZFS dataset used as the root filesystem, rolled back on each boot for impermanence.
        Without a `@blank` snapshot, it must have no child filesystems or volumes.
      '';
      type = with lib.types; nullOr str;
      default = null;
      example = "p1/local/root";
    };
    rootSubvolume = lib.mkOption {
      description = ''
        Top-level Btrfs subvolume mounted at /, deleted and recreated on every
        boot. Keep /nix and persistDir on separate filesystems or subvolumes.
      '';
      type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_@+][A-Za-z0-9_@+.-]*");
      default = null;
      example = "@root";
    };
  };

  config = lib.mkIf cfg.impermanence.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = options ? disko;
          message = "disko module must be imported.";
        }
        {
          assertion = options ? environment.persistence;
          message = "impermanence module must be imported.";
        }
        {
          assertion = (cfg.impermanence.rootDataset != null) != (rootSubvolume != null);
          message = "idr.preset.impermanence.enable requires exactly one of rootDataset or rootSubvolume.";
        }
      ];
    }

    (lib.optionalAttrs (options ? disko && options ? environment.persistence) {
      # Impermanence copies existing parent permissions from persistent
      # storage. DynamicUser requires this boundary on every activation.
      system.activationScripts.createPersistentStorageDirs.text = lib.mkBefore ''
        ${pkgs.coreutils}/bin/install -d -o root -g root -m 0700 ${lib.escapeShellArg "${cfg.impermanence.persistDir}/var/lib/private"} /var/lib/private
      '';
      environment.persistence.${cfg.impermanence.persistDir} = {
        hideMounts = true;
        directories = [
          "/var/log"
          "/var/lib/nixos"
          "/var/lib/systemd/coredump"
          # A persistent timer runs what it missed while the machine was down
          # by the time of its last run, which it keeps here.
          "/var/lib/systemd/timers"
          "/var/lib/containers"
        ];
        files = [
          "/etc/machine-id"
        ];
      };

      fileSystems.${cfg.impermanence.persistDir}.neededForBoot = true;

      virtualisation.vmVariantWithDisko.virtualisation.fileSystems = {
        "${cfg.impermanence.persistDir}" = lib.mkForce config.fileSystems."${cfg.impermanence.persistDir}";
      };
    })

    (lib.mkIf (rootSubvolume != null) {
      assertions = [
        {
          assertion =
            (root.fsType or null)
            == "btrfs"
            && rootDevice != null
            && lib.hasPrefix "/dev/" rootDevice
            && lib.any (option: builtins.elem option ["subvol=${rootSubvolume}" "subvol=/${rootSubvolume}"]) (root.options or []);
          message = "idr.preset.impermanence.rootSubvolume must match the Btrfs root filesystem and use a /dev/ device path.";
        }
        {
          assertion = outsideRoot "/nix" && outsideRoot cfg.impermanence.persistDir;
          message = "Btrfs impermanence requires /nix and persistDir on filesystems or subvolumes outside rootSubvolume. A bind mount counts by the filesystem that holds its source, which needs neededForBoot.";
        }
      ];

      boot.initrd.systemd.services.initrd-rollback-root = let
        deviceUnit = "${utils.escapeSystemdPath rootDevice}.device";
      in {
        description = "Reset the Btrfs root subvolume";
        requires = [deviceUnit];
        # A resume from hibernation runs before this target and needs the old root.
        after = [deviceUnit "local-fs-pre.target"];
        requiredBy = ["sysroot.mount"];
        before = ["sysroot.mount"];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          mountpoint=/run/idr-impermanence-root
          mkdir -p "$mountpoint"
          mount -t btrfs -o subvolid=5 ${lib.escapeShellArg rootDevice} "$mountpoint"
          trap 'umount "$mountpoint"; rmdir "$mountpoint"' EXIT
          root="$mountpoint"/${lib.escapeShellArg rootSubvolume}
          if [[ -e "$root" ]]; then
            btrfs subvolume delete --recursive --commit-after "$root"
          fi
          btrfs subvolume create "$root"
        '';
      };
    })

    (lib.mkIf (cfg.impermanence.rootDataset != null) {
      # A plain build-vm replaces the machine's filesystems with a non-ZFS root.
      assertions = lib.optionals (!(config.virtualisation.useDefaultFilesystems or false) || (root.fsType or null) == "zfs") [
        {
          assertion = (root.fsType or null) == "zfs" && rootDevice == cfg.impermanence.rootDataset;
          message = "idr.preset.impermanence.rootDataset must be the ZFS dataset mounted at /.";
        }
        {
          assertion = outsideRoot "/nix" && outsideRoot cfg.impermanence.persistDir;
          message = "ZFS impermanence requires /nix and persistDir on filesystems separate from rootDataset. A bind mount counts by the filesystem that holds its source, which needs neededForBoot.";
        }
      ];

      # Package-wide service paths copy every executable into the initrd.
      boot.initrd.systemd.extraBin = {
        "chattr" = "${pkgs.e2fsprogs}/bin/chattr";
        "find" = "${pkgs.findutils}/bin/find";
        "jq" = "${pkgs.jq}/bin/jq";
      };
      boot.initrd.systemd.services.initrd-rollback-root = {
        after = ["zfs-import.target"];
        before = ["sysroot.mount"];
        description = "Rollback root fs";
        serviceConfig.Type = "oneshot";
        unitConfig.DefaultDependencies = "no";
        wantedBy = ["initrd.target"];
        script = ''
          set -o pipefail
          root_dataset=${lib.escapeShellArg cfg.impermanence.rootDataset}
          if zfs list "$root_dataset"; then
            if zfs list -t snapshot "$root_dataset@blank"; then
              zfs rollback -r "$root_dataset@blank"
            else
              datasets=$(zfs list -H -o name -t filesystem,volume -d 1 "$root_dataset") || exit 1
              if [[ "$datasets" != "$root_dataset" ]]; then
                echo "Refusing the first reset of $root_dataset because it would destroy its child datasets." >&2
                exit 1
              fi

              # Create empty snapshot & reboot
              properties=$(zfs get -jp -s local,received all "$root_dataset")
              altroot=$(zpool get -H -o value altroot "''${root_dataset%%/*}")
              temporary_dataset="$root_dataset-impermanence-tmp"
              temporary_mount=/run/idr-impermanence-root

              if zfs list -t snapshot "$root_dataset@impermanence-tmp"; then
                zfs destroy -R "$root_dataset@impermanence-tmp"
              fi
              zfs snapshot "$root_dataset@impermanence-tmp"
              zfs clone -u "$root_dataset@impermanence-tmp" "$temporary_dataset"
              mount_options=rw
              if [[ $(zfs get -H -o value mountpoint "$temporary_dataset") != legacy ]]; then
                mount_options+=,zfsutil
              fi
              mkdir -p "$temporary_mount"
              mount -t zfs -o "$mount_options" "$temporary_dataset" "$temporary_mount"
              find "$temporary_mount" -type "f,d" -exec chattr -i {} \;
              find "$temporary_mount" -mindepth 1 -delete
              umount "$temporary_mount"
              rmdir "$temporary_mount"

              # Promotion preserves keylocation; the count properties are read-only.
              jq -j --arg altroot "$altroot" '
                .datasets[].properties
                | del(.keylocation, .filesystem_count, .snapshot_count)
                | to_entries[]
                | if .key == "mountpoint" and (.value.value | startswith("/"))
                    and $altroot != "-" and $altroot != "/"
                  then .value.value |= (ltrimstr($altroot) | if . == "" then "/" else . end)
                  else . end
                | "\(.key)=\(.value.value)\u0000"
              ' <<< "$properties" | while IFS= read -r -d "" property; do
                zfs set -u "$property" "$temporary_dataset"
              done

              zfs promote "$temporary_dataset"
              zfs snapshot "$temporary_dataset@blank"
              zfs rename -u "$root_dataset" "$temporary_dataset-legacy"
              zfs rename -u "$temporary_dataset" "$root_dataset"
              zfs destroy -R "$temporary_dataset-legacy"
              zfs destroy -R "$root_dataset@impermanence-tmp"
              systemctl reboot
            fi
          fi
        '';
      };
    })
  ]);
}
