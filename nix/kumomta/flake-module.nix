top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.kumomta = {
    config,
    options,
    ...
  }: let
    directories = top.idr-lib.concatMapServices (_: service:
      lib.optionals ((service.idr or {}) ? kumomta || (service.idr or {}) ? mailpit)
      (lib.mapAttrsToList (_: directory: {
        inherit directory;
        mode = "0700";
      }) (removeAttrs service.idr.stateDirectories (lib.attrNames service.idr.dataDirs))))
    config.system.services;
  in {
    config = lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && directories != []) {
        ${config.idr.preset.impermanence.persistDir}.directories = directories;
      };
    };
  };

  flake.modules.service.mailpit = lib.modules.importApply ./mailpit.nix top;
  flake.modules.service.kumomta = lib.modules.importApply ./service-module.nix top;

  idr.reminders.kumomta-spool-directories = {
    description = ''
      Check whether kumod creates its spool directories before registering
      them with the disk monitor. Once it does, remove mkdir from the mail
      gateway's ExecStartPre and run the kumomta check.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.kumomta-mime-children = {
    description = ''
      Check whether KumoMTA exposes the immediate children of a MIME part to
      Lua. Once it does, use that API in twilio_content.lua, remove
      mime-children.patch from the package and run the kumomta-twilio check.
      The simplified structure can omit parts, including text/x-amp-html.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.kumomta-http-attempt = {
    description = ''
      Check whether kumo.http exposes connection failures separately from
      ambiguous request failures and can disable redirects and retries.
      Once it does, use those options in the Twilio policy, remove
      http-attempt.patch from the package and run the kumomta-twilio check.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.kumomta-package = {
    description = ''
      Check whether nixpkgs packages KumoMTA.

      In the NixOS release nixpkgs follows, check kumomta. If it is a release
      that KumoMTA still supports and it installs kumod, kcli, tsa-daemon and
      the policy helpers under share/kumomta, use it and remove
      nix/kumomta/package.nix with its idr.packages entry.
    '';
    lastReviewedAt = 1796688000; # 2026-12-08 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.kumomta-validation-resolv-conf = {
    description = ''
      Check whether kumod --validate runs without /etc/resolv.conf.

      KumoMTA's dns-resolver crate parses /etc/resolv.conf for its default
      resolver, also when kumo.dns.configure_resolver replaces it, and
      panics without the file. If a KumoMTA release no longer does, remove
      the stand-in resolv.conf and libredirect from the validation in
      nix/kumomta/service-module.nix, and let init.lua configure a resolver
      that answers nothing while _VALIDATING_CONFIG.
    '';
    lastReviewedAt = 1796688000; # 2026-12-08 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: let
    kumomta = pkgs.callPackage ./package.nix {};
  in {
    idr.packages.kumomta = {
      package = kumomta;
      # A release's tag is its date and commit, as 2026.09.29-b90d8bc1; the
      # date is the version.
      update = pkgs.writeShellScript "update-kumomta" ''
        exec ${lib.getExe pkgs.nix-update} --flake kumomta \
          --version-regex '^([0-9.]+)-[0-9a-f]+$'
      '';
    };
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform kumomta) {
      idr-kumomta = pkgs.callPackage ./kcli.nix {inherit kumomta;};
    };
  };
}
