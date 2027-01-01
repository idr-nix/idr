top: _: {
  imports = top.idr-lib.importApplyAll top [./checks/admission.nix];

  perSystem = {
    lib,
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-etcd-admission = {
        package = pkgs.callPackage ./. {};
        update = pkgs.writers.writeNu "update-idr-etcd-admission" ''
          cd nix/etcd/admission
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
