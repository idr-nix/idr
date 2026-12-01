top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/gateway.nix];

  flake.modules.service = {
    agentgateway = lib.modules.importApply ./client.nix top;
    agentgateway-server = lib.modules.importApply ./server.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    {
      idr.packages.agentgateway = {
        package = pkgs.callPackage ./package.nix {};
        update = pkgs.writeShellScript "update-agentgateway" ''
          exec ${lib.getExe pkgs.nix-update} --flake agentgateway \
            --custom-dep src-x86_64-linux --custom-dep src-aarch64-linux
        '';
      };
    }
    // lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages.idr-agentgateway-supervisor = pkgs.callPackage ./supervisor {};
    };

  idr.reminders.agentgateway-package = {
    description = ''
      Check whether nixpkgs packages agentgateway.

      In the NixOS release nixpkgs follows, check agentgateway. If it is a
      release that agentgateway still supports, use it and remove
      nix/agentgateway/package.nix with its idr.packages entry.
    '';
    lastReviewedAt = 1796075295; # 2026-11-30 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
