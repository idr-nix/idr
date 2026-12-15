top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  idr.reminders.secret-group-range = {
    description = ''
      Check whether NixOS supports separate automatic GID pools by group.
      Once it does, replace allocate-groups.nu and its dependency on the
      users activation script's gid-map format. Run runtime-secrets-reload.
    '';
    lastReviewedAt = 1797379200; # 2026-12-16 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  flake.modules.nixos.secrets = lib.modules.importApply ./nixos-module.nix top;
}
