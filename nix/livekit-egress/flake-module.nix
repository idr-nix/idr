top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/recording.nix ./checks/web.nix];

  flake.modules.service.livekit-egress = lib.modules.importApply ./service-module.nix top;

  idr.reminders.livekit-egress-log-urls = {
    description = ''
      Check whether Egress redacts web and template URLs and stream keys
      in request validation, browser launch and PSRPC logs. Once they are
      safe, remove LogFilterPatterns in nix/livekit-egress/service-module.nix
      and verify livekit-egress-web with debug logging.
    '';
    lastReviewedAt = 1798299916;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.livekit-egress-mesh-dns = {
    description = ''
      Check whether Chromium resolves mesh AAAA records in a namespace
      without a route to public IPv6. Remove the chrome_flags.enable-features
      default and its guide text when livekit-egress-web passes without
      EnableIPv6ReachabilityOverride.
    '';
    lastReviewedAt = 1798299916;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.livekit-egress-videorate = {
    description = ''
      Check whether nixpkgs' gst-plugins-base has the videorate fix from
      https://gitlab.freedesktop.org/gstreamer/gstreamer/-/merge_requests/12172.
      Once it does, remove the gstBase override in nix/livekit-egress/package.nix
      and use gst-plugins-base directly. Exercise video recording through segment close.
    '';
    lastReviewedAt = 1798298725;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  idr.reminders.livekit-egress-isobmff = {
    description = ''
      Check if nixpkgs enables isobmff in gst-plugins-rs again or if the
      Bayer camera tests pass with the current qtdemux. Once they pass,
      remove the doCheck override on gstRust in nix/livekit-egress/package.nix
      and check an AAC recording in a fragmented MP4.
    '';
    lastReviewedAt = 1798298725;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }: {
    idr.packages.livekit-egress.package = pkgs.callPackage ./package.nix {
      # Egress uses the faac GStreamer element for every AAC encoder.
      faac =
        (import top.inputs.nixpkgs {
          inherit system;
          config.allowUnfreePredicate = p: lib.getName p == "faac";
        }).faac;
    };
  };
}
