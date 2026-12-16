_: {...}: {
  flake.modules.nixos.private-groups = ./nixos-module.nix;

  idr.reminders.private-id-range = {
    description = ''
      Check whether NixOS supports separate automatic UID and GID pools.
      Once it does, replace allocate-ids.nu, its use of systemd-sysusers
      for missing accounts, and its dependency on the users activation
      script's saved ID maps. Run runtime-secrets-reload and nix-grpc-store-farm.
    '';
    lastReviewedAt = 1797379200; # 2026-12-16 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
