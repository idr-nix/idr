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
        update = pkgs.writers.writeNu "update-agentgateway" ''
          exec ${lib.getExe pkgs.nix-update} --flake agentgateway.forUpdate --subpackage ui --override-filename nix/agentgateway/package.nix
        '';
      };
    }
    // lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages.idr-agentgateway-supervisor = pkgs.callPackage ./supervisor {};
    };

  idr.reminders.agentgateway-drain = {
    description = ''
      Check whether agentgateway drains with THREADING_MODE=thread_per_core
      without nix/agentgateway/drain.patch.

      On SIGTERM, Gateway::run in crates/agentgateway/src/proxy/gateway.rs
      waits for the listener of the other mode, but not for the threads of
      this one, which end with their connections. The patch has it wait for
      them, and keeps each thread until all have drained, as an MCP session
      may use tasks of another thread. It also drops the subscription to
      binds before it waits, or the process would open the listeners of a
      later configuration and accept nothing on them. Once a release does
      all three, remove the patch and package upstream's release binaries
      again, which build in seconds: take package.nix and the update script
      of this entry from `git show fafb16a5:nix/agentgateway/<file>`, with
      the new version and hashes. Then run agentgateway-gateway, which holds
      an MCP call open while a new process takes over.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.agentgateway-package = {
    description = ''
      Check whether nixpkgs packages agentgateway.

      In the NixOS release nixpkgs follows, check agentgateway. If it is a
      release that agentgateway still supports, use it with drain.patch, as
      long as agentgateway-drain needs it, and remove the rest of
      nix/agentgateway/package.nix.
    '';
    lastReviewedAt = 1796075295; # 2026-11-30 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
