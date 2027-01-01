top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.kubelet-serving-approver = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubelet-serving-approver = {
      package = pkgs.callPackage ./approver {};
      # The Kubernetes pin supplies client-go, including its vendored dependencies.
      update = pkgs.writers.writeNu "update-idr-kubelet-serving-approver" ''
        ^nix flake update nixpkgs
      '';
    };
  };
}
