top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/ca.nix];

  flake.modules.service.step-ca = lib.modules.importApply ./service-module.nix top;
  flake.modules.service.certificates = lib.modules.importApply ./client/service-module.nix top;
  flake.modules.nixos.certificates = lib.modules.importApply ./client/nixos-module.nix top;

  idr.reminders.step-ca-ssh-metrics = {
    description = ''
      Run the step-ca check with unpatched pkgs.step-ca. Once it counts
      refused SSH signings, remove ssh-metrics.patch and this reminder.
      Restore the package option's default and defaultText to pkgs.step-ca.
      Remove the notes on SSH restarts and package overrides from the
      settings description and the guide.
    '';
    lastReviewedAt = 1798761600; # 2027-01-01 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
