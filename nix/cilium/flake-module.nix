top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.cilium-agent = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.cilium = lib.modules.importApply ./nixos-module.nix top;

  idr.reminders.cilium-btf = {
    description = ''
      Check whether the Cilium image includes the cilium/ebpf change
      that skips .extra files in btf.Cache.Modules. Once it does, remove
      the filtered BTF mount from nix/cilium/start.nu and this reminder.
      Run cilium-broker on a kernel that exposes /sys/kernel/btf/vmlinux.extra
      and verify that Pods reach their Services.
    '';
    lastReviewedAt = 1798588800; # 2026-12-30 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }: {
    idr.packages =
      {
        cilium = {
          package = pkgs.callPackage ./package.nix {};
          update = pkgs.writers.writeNu "update-cilium" {
            makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.kubernetes-helm pkgs.skopeo pkgs.nix-prefetch-docker])];
          } (builtins.readFile ../kubernetes-addons/lock-image.nu + builtins.readFile ./update.nu);
        };
      }
      // lib.optionalAttrs (lib.elem system ["x86_64-linux" "aarch64-linux"]) {
        idr-cilium-broker = {
          package = pkgs.callPackage ./broker {};
          update = pkgs.writers.writeNu "update-idr-cilium-broker" ''
            cd nix/cilium/broker
            let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
            $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
          '';
        };
      };
  };
}
