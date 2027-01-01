top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/streams.nix ./checks/whip.nix];

  flake.modules.service.livekit-ingress = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.livekit-ingress.package = pkgs.callPackage ./package.nix {};
  };

  idr.reminders.livekit-ingress-logs = {
    description = ''
      Check whether LiveKit Ingress has stopped logging RTMP and WHIP
      stream keys, SDP offers and signed URLs in GStreamer errors. Once
      it has, remove the log substitutions in nix/livekit-ingress/package.nix
      and check the journal during successful and failed publications.
    '';
    lastReviewedAt = 1798298934;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
}
