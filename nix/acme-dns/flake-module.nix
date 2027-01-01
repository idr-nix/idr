top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.acme-dns = lib.modules.importApply ./service-module.nix top;

  idr.reminders.acme-dns-postgresql = {
    description = ''
      Check whether acme-dns exits or retries when PostgreSQL is unavailable
      at startup. Version 2.0.2 starts serving without creating its tables.
      Once fixed, remove the pgbench probe from nix/acme-dns/start.nu and
      service-module.nix. Verify late database creation with the acme-dns
      check and remove this reminder.
    '';
    lastReviewedAt = 1798588800; # 2026-12-30 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
