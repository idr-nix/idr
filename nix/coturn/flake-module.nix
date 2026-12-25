top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/gateway.nix ./checks/evaluation.nix];

  flake.modules.service.coturn = lib.modules.importApply ./gateway.nix top;

  idr.reminders.coturn-patches = {
    description = ''
      Check whether coturn releases make idr's patches of it unnecessary, and
      drop those that they do.

      - nix/coturn/coturn-tcp-relay-port-lock.patch: two turnserver processes
        of one user never bind the same TCP relay port (RFC 6062), although
        the relay sockets take SO_REUSEPORT.
      - nix/coturn/coturn-allowed-peer-scope.patch: allowed-peer-ip admits
        peers in link-local and unique-local scopes, which coturn 4.16
        refuses whatever the lists say.

      When turnutils_uclient counts every ChannelData frame in a single
      TLS read, replace the frame count in nix/connectivity/server/checks/server.nix
      with the same lossless check as for UDP and DTLS.
    '';
    lastReviewedAt = 1796083200; # 2026-12-01 UTC
    reviewIntervalSec = 365 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      coturn = pkgs.callPackage ./package.nix {};
      idr-coturn = pkgs.callPackage ./supervisor {};
    };
  };
}
