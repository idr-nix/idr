top: moduleArgs @ {
  inputs,
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.idr.preset;
in {
  options.idr.preset.base = {
  };

  config = lib.mkIf cfg.base.enable (lib.mkMerge [
    {
      nixpkgs.overlays = [
        (_: prev: {
          switch-to-configuration-ng = prev.switch-to-configuration-ng.overrideAttrs (old: {
            patches = lib.unique ((old.patches or []) ++ [./switch-resume.patch]);
          });
        })
      ];

      systemd.settings.Manager = {
        DefaultRestartSec = lib.mkDefault "5s";
        DefaultStartLimitIntervalSec = lib.mkDefault "0";
        DefaultTimeoutStartSec = lib.mkDefault "90s";
        DefaultTimeoutStopSec = lib.mkDefault "90s";
        DefaultTimeoutAbortSec = lib.mkDefault "90s";
      };
    }
    {
      # Members see every process and its arguments. Give the group to a trusted
      # service through SupplementaryGroups, never to a user manager, whose
      # units would inherit it. ProtectProc=invisible in the service cancels it.
      users.groups.proc.gid = config.ids.gids.proc;

      # systemd reads the arguments of a unit's processes for any caller,
      # whatever that caller sees in /proc. A call can omit the interface, so
      # the rules name only the member. The last matching rule of a context
      # applies: these have to follow systemd's own, which allow the calls.
      services.dbus.packages = lib.mkAfter [
        (pkgs.writeTextDir "share/dbus-1/system.d/idr-process-privacy.conf" ''
          <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
            "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
          <busconfig>
            <policy context="default">
              <deny send_destination="org.freedesktop.systemd1" send_member="GetUnitProcesses"/>
              <deny send_destination="org.freedesktop.systemd1" send_member="GetProcesses"/>
            </policy>
            <policy group="proc">
              <allow send_destination="org.freedesktop.systemd1" send_member="GetUnitProcesses"/>
              <allow send_destination="org.freedesktop.systemd1" send_member="GetProcesses"/>
            </policy>
          </busconfig>
        '')
      ];
    }
    # systemd-nspawn mounts the /proc of a NixOS container itself. systemd does
    # so for a unit with ProtectKernelTunables, ProtectControlGroups or
    # ProcSubset, which then sees every process without ProtectProc=invisible.
    (lib.mkIf (!config.boot.isNspawnContainer) {
      boot.specialFileSystems."/proc".options = ["hidepid=2" "gid=${toString config.ids.gids.proc}"];
    })
    (lib.mkIf (!config.boot.isContainer) {
      systemd.services = lib.listToAttrs (map (swap:
        lib.nameValuePair "mkswap-${swap.deviceName}" {
          # The mapper's first udev probe can precede mkswap, leaving its
          # systemd device unready. Probe again once the swap signature exists.
          postStart = lib.mkAfter ''
            ${pkgs.systemd}/bin/udevadm trigger --action=change ${lib.escapeShellArg (toString swap.realDevice)}
          '';
        }) (builtins.filter
        (swap: swap.randomEncryption.enable && lib.hasPrefix "/dev/" swap.device)
        config.swapDevices));
    })
  ]);
}
