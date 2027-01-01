top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/bridge.nix];

  flake.modules.service.mautrix-telegram = lib.modules.importApply ./service-module.nix top;

  idr.reminders.mautrix-telegram-bot-token = {
    description = ''
      Check logoutBotAPI in pkg/connector/loginbot.go of a new
      mautrix-telegram release. Remove bot-token.patch and its entry in
      nix/mautrix-telegram/package.nix once the errors of both
      http.NewRequestWithContext and client.Do leave out the request URL,
      which contains the bot token. A patch that no longer applies does
      not show this.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: {
    idr.packages.mautrix-telegram.package = pkgs.callPackage ./package.nix {};
  };
}
