top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/gateway.nix
    ./checks/services.nix
    ./checks/failover.nix
  ];

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages.idr-ipsec-controller = pkgs.callPackage ./controller {};
    };

  flake.modules = {
    nixos.ipsec = lib.modules.importApply ./vpn.nix top;
    service.ipsec = lib.modules.importApply ./gateway.nix top;
  };
}
