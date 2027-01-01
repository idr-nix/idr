top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.kubernetes-ceph-csi = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.kubernetes-ceph-csi = lib.modules.importApply ./nixos-module.nix top;
  perSystem = {
    pkgs,
    system,
    ...
  }: {
    idr.packages =
      {
        ceph-csi = {
          package = import ./package.nix pkgs;
          update = pkgs.writers.writeNu "update-ceph-csi" {
            makeWrapperArgs = ["--prefix" "PATH" ":" (pkgs.lib.makeBinPath [pkgs.skopeo pkgs.gnutar pkgs.gzip pkgs.nix])];
          } (builtins.readFile ./update.nu);
        };
      }
      // lib.optionalAttrs (lib.elem system ["x86_64-linux" "aarch64-linux"]) {
        idr-csi-node = {
          package = pkgs.callPackage ./node {};
          update = pkgs.writers.writeNu "update-idr-csi-node" ''
            cd nix/kubernetes-ceph-csi/node
            let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
            $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
          '';
        };
        idr-raw-block = {
          package = pkgs.callPackage ./raw-block/program {};
          update = pkgs.writers.writeNu "update-idr-raw-block" ''
            cd nix/kubernetes-ceph-csi/raw-block/program
            let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
            $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
          '';
        };
      };
  };
}
