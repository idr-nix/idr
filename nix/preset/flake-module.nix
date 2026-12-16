top: {
  lib,
  flake-parts-lib,
  ...
}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.preset = flake-parts-lib.importApply ./nixos-module.nix top;

  idr.reminders.switch-resume = {
    description = ''
      Check whether switch-to-configuration-ng in nixpkgs discards pending
      actions for units removed after an interrupted switch, including
      instances whose drop-ins disappeared while the template remains.

      Run preset-container-restart without the overlay in base/systemd.nix.
      Once it passes and manually started instances still recover, remove
      the overlay, base/switch-resume.patch and this reminder.
    '';
    lastReviewedAt = 1798124076; # 2026-12-24 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.ovmf-nvme-boot = {
    description = ''
      Check whether QEMU reports the namespace EUI-64 on the controller's
      boot path or OVMF matches this path when the EUI-64 is missing.
      Try nixpkgs' unmodified OVMF for x86_64 in copy-extra-files and
      local-vm-installation. Once installed NVMe disks boot first with
      the ISO attached and blank disks still boot the installer, remove
      the x86_64 override in firmware.nix, nvme-boot.patch and this reminder.
    '';
    lastReviewedAt = 1798627606; # 2026-12-30 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: {
    legacyPackages.idrQemuBuilders = {
      inherit (pkgs) writeShellApplication writeText;
    };

    packages = let
      imageBuildVm = pkgs.callPackage ./base/qemu/image-build-vm.nix {
        inherit (top.inputs.nixpkgs.lib) nixosSystem;
        linuxSystem = "${pkgs.stdenv.hostPlatform.parsed.cpu.name}-linux";
      };
      # Resolve the Linux guest only when image building is requested, so the
      # native Darwin runtime and default shell do not require a Linux builder.
      imageBuildVmLauncher =
        pkgs.writers.writeNuBin "idr-qemu-image-build-vm" {
          makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.nix pkgs.vfkit])];
        } ''
          def --wrapped main [...args: string] {
            exec ${lib.getExe pkgs.nix} -L run ${lib.escapeShellArg "${top.self}#idr-qemu-image-build-vm"} -- ...$args
          }
        '';
    in
      {
        idr-qemu-runtime = pkgs.callPackage ./base/qemu/runtime.nix {
          imageBuildVm = lib.optionalDrvAttr pkgs.stdenv.hostPlatform.isDarwin imageBuildVmLauncher;
        };
      }
      // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        idr-qemu-image-build-vm = imageBuildVm;
        idr-qemu-image-build-vm-launcher = imageBuildVmLauncher;
      }
      // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        idr-qemu-firmware = pkgs.callPackage ./base/qemu/firmware.nix {};
        idr-qemu-installer = import ./base/qemu/installer.nix {
          inherit pkgs;
          nixosImages = top.inputs.nixos-images;
        };
      };
  };
}
