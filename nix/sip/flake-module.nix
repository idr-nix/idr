top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/gateway.nix ./checks/trunks.nix ./checks/media.nix ./checks/private.nix ./checks/call-store.nix ./checks/records.nix];

  flake.modules.service = {
    sip = lib.modules.importApply ./app.nix top;
    sip-gateway = lib.modules.importApply ./gateway.nix top;
  };

  idr.reminders.sip-patches = {
    description = ''
      Check whether Kamailio and rtpengine releases make idr's patches of
      them unnecessary, and drop those that they do.

      - nix/sip/kamailio-tls-server-name.patch: an outbound TLS connection
        without a server name of its own sends its profile's server_name as
        SNI, on which every TLS trunk relies; verified connections check the
        server's name (verify_server_name, Kamailio commit f9ef0dd); with
        tls_connection_match_domain, a request without a profile takes any
        connection to the address; and a connection that asks for a profile
        that is not there fails. Drop each hunk once a release does the same.
      - nix/sip/kamailio-redis-timeout.patch: db_redis's commands fail after
        the connection's timeout when the server does not answer, and a
        reconnect that fails while appending a command reads as a failure.
      - nix/sip/kamailio-sipdump-drop.patch: sipdump writes no message that
        its event route drops, received or sent (its event route ran without
        the context whose drop flag it checks).
      - nix/sip/kamailio-topoh-ipv6.patch: topoh's per-socket mask encloses
        IPv6 hosts in brackets in Via, Contact and Record-Route headers.
      - nix/sip/kamailio-file-out.patch: drop this when the parent no longer
        closes the writer process's stream on shutdown (upstream 5f5b6847b).
        With the multi-worker version, also replace the timer_interval
        parameter in kamailio.cfg and check CDR rotation in sip-records.
      - nix/sip/rtpengine-restore.patch: calls restored from Redis keep the
        SRTP indexes of what they send (the commented-out out_srtp_index in
        daemon/redis.c), the SRTP keys of their DTLS handshakes instead of
        starting new ones (the "XXX dtls" there), which payload types they
        convert (for_transcoding, which redis.c does not save), and their
        recording channels (media_rec_slots, media_rec_slot).
      - nix/sip/rtpengine-recording.patch: without the kernel module, the
        recording method proc sends recorded streams to the recording
        daemon, over abstract Unix sockets, which it binds with table -1;
        the daemon takes the calls already in its spool when it starts, and
        writes out a finished recording before it notifies of it and frees
        the stream's buffer after fclose() (it freed it before).

      Remove `open = false` from the trunk sets in nix/sip/gateway.nix
      once all deployed SIP supervisors can read gateway.json without
      the open field during a reload.
    '';
    lastReviewedAt = 1795765000; # 2026-11-27 UTC
    reviewIntervalSec = 365 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: {
    idr.packages.rtpengine = {
      package = pkgs.callPackage ./rtpengine.nix {};
      # Stays on the mr13.5 series, which has long-term support.
      update = pkgs.writeShellScript "update-rtpengine" ''
        exec ${lib.getExe pkgs.nix-update} --flake rtpengine \
          --version-regex '^mr(13\.5\.[0-9.]+)$'
      '';
    };
    # Follows nixpkgs' Kamailio, which builds on Linux only.
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.kamailio) {
      kamailio = pkgs.callPackage ./kamailio.nix {};
      idr-sip-supervisor = pkgs.callPackage ./supervisor {};
      idr-sip-rtpengine = pkgs.callPackage ./launcher {};
      idr-sip-records = pkgs.callPackage ./records {};
      idr-sip-common = (pkgs.callPackage ../haskell/package-set.nix {}).idr-sip-common;
      idr-sip-valkey-loaded = pkgs.callPackage ./valkey-loaded {};
    };
  };
}
