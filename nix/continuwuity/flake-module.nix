top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/ha.nix ./checks/rtc.nix ./checks/server.nix];

  flake.modules.service.continuwuity = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.continuwuity = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-continuwuity" ''
        exec ${lib.getExe pkgs.nix-update} --flake continuwuity.forUpdate --override-filename nix/continuwuity/package.nix
      '';
    };
  };

  idr.reminders = let
    reminder = description: {
      inherit description;
      lastReviewedAt = 1798243200; # 2026-12-26 UTC
      reviewIntervalSec = 30 * 24 * 60 * 60;
    };
  in {
    continuwuity-package = reminder ''
      When nixpkgs' matrix-continuwuity includes the 26.11.1 dependency
      fixes, drop the release override in nix/continuwuity/package.nix.
      Keep cargoHash while the MatrixRTC backport changes Cargo.lock.
      Once nix-update checks merged patches after updating cargoHash,
      drop forUpdate and update continuwuity directly.
      After all patches are gone, use pkgs.matrix-continuwuity directly,
      remove idr.packages.continuwuity and run the Continuwuity checks.
    '';
    continuwuity-delayed-events = reminder ''
      Check the release for delayed events (MSC4140) from
      https://forgejo.ellis.link/continuwuation/continuwuity/pulls/2583.
      Once included, remove the 2583 backport from package.nix and check
      that MatrixRTC disconnects still send the delegated leave.
      Remove delayed-events.patch once upstream advertises
      org.matrix.msc4140 in unstable_features itself, or the Matrix JS
      SDK in Element Web and Element Call accepts
      org.matrix.msc4140.stable.
    '';
    continuwuity-livekit = reminder ''
      Check for native MatrixRTC token issuance from
      https://forgejo.ellis.link/continuwuation/continuwuity/pulls/2671.
      Once included, remove the 2671 backport, update the Cargo hash
      and test membership, reconnects and webhook verification.
      Remove matrix-rtc.patch when the native receiver accepts
      overlapping webhook keys and delayed departures after a
      reconnect leave the new session intact. Check the webhook
      warning matched by telemetry.nix against the new log message.
    '';
    continuwuity-appservices = reminder ''
      Check https://forgejo.ellis.link/continuwuation/continuwuity/issues/2322
      for registration files kept separate from admin-managed bridges
      and https://forgejo.ellis.link/continuwuation/continuwuity/issues/2743
      for redaction of bridge tokens. Once upstream also provides the
      initial admin token privately, remove appservices.patch and check
      a fresh start with a bridge, registration changes and removal.
      Remove createMedia from service-module.nix when a bad registration
      on the first start can be corrected and retried with the same data.
    '';
    continuwuity-oidc = reminder ''
      Check src/service/oidc/mod.rs in a new Continuwuity release for
      retries when issuer discovery fails at startup. Remove oidc.patch
      when a server starting during an issuer outage can serve existing
      sessions, fail new logins promptly and resume them on recovery
      without restarting. Check the discovery warning matched by
      telemetry.nix against the new log message.
    '';
    continuwuity-media = reminder ''
      Check whether src/service/media/mod.rs waits for the file write
      to finish before acknowledging an upload. Remove media.patch when
      a completed upload survives immediate host failure in the HA check.
    '';
    continuwuity-display = reminder ''
      Check admin show-config with credentials in the SMTP URI, proxy,
      antispam, OIDC, reCAPTCHA and startup commands. Remove display.patch
      once a released Continuwuity redacts these fields on its own.
    '';
  };
}
