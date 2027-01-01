top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules = {
    service.containerd = lib.modules.importApply ./service-module.nix top;
    nixos.containerd = lib.modules.importApply ./nixos-module.nix top;
  };

  idr.reminders.containerd-shim-idr = {
    description = ''
      The runtime adapter in nix/containerd/shim exists because neither the
      worker nor runc may ID-map a file system that the host mounted. Check
      whether containerd or runc can now use host-prepared ID-mapped mounts,
      or the kernel lets a user namespace map such mounts for its children.
      Then select views upstream and remove the adapter. Also review the
      vendored task API it intercepts after each containerd update.
    '';
    lastReviewedAt = 1797379200; # 2026-12-16 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.containerd-shim-idr = {
        package = pkgs.callPackage ./shim {};
        # The adapter follows the containerd source of the pinned nixpkgs.
        update = pkgs.writers.writeNu "update-containerd-shim-idr" ''
          ^nix flake update nixpkgs
        '';
      };
      idr.packages.idr-containerd-roots = {
        package = pkgs.callPackage ./roots {};
        update = pkgs.writers.writeNu "update-idr-containerd-roots" ''
          cd nix/containerd/roots
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
