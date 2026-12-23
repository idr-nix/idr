top: moduleArgs @ {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.preset;
in {
  options.idr.preset.base.serialConsole = {
    enable = lib.mkOption {
      description = ''
        Whether to enable a serial console.
      '';
      type = lib.types.bool;
      default = true;
    };
    device = lib.mkOption {
      description = ''
        Serial console device. The aarch64 default is the PL011 UART used by
        QEMU's virt machine and many ARM servers. Its login prompt starts
        only on a machine where the kernel finds a UART behind the device.
      '';
      type = lib.types.str;
      default =
        if pkgs.stdenv.hostPlatform.isAarch64
        then "ttyAMA0"
        else "ttyS0";
      defaultText = lib.literalExpression ''if pkgs.stdenv.hostPlatform.isAarch64 then "ttyAMA0" else "ttyS0"'';
    };
  };

  config = lib.mkIf (cfg.base.enable && cfg.base.serialConsole.enable && !config.boot.isContainer) {
    # systemd-getty-generator starts a serial getty for the kernel console.
    boot.kernelParams = lib.mkAfter [
      "console=tty0"
      "console=${cfg.base.serialConsole.device},115200n8"
    ];

    # The kernel accepts a console on a legacy port that the machine does not
    # have. Its type is 0 then, and agetty would fail and restart forever.
    # NixOS names its drop-ins overrides.conf: one of that name for the instance
    # would hide the template's.
    systemd.packages = [
      (pkgs.writeTextDir "etc/systemd/system/serial-getty@${cfg.base.serialConsole.device}.service.d/idr-uart.conf" ''
        [Service]
        ExecCondition=${lib.getExe pkgs.gnugrep} -qvx 0 /sys/class/tty/%I/type
      '')
    ];
  };
}
