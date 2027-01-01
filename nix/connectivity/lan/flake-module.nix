top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/discovery.nix];

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-connectivity-lan = {
        package = pkgs.callPackage ./discovery {};
        update = pkgs.writers.writeNu "update-idr-connectivity-lan" ''
          cd nix/connectivity/lan/discovery
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };

  idr.reminders.connectivity-lan-pktinfo = {
    description = ''
      Check whether the Haskell package network reads the interface index of
      IPv4 packet information (IPv4PktInfo) as 32 bits, which 3.2.9.0 reads
      as 64. Once it does, take the index as it is in
      nix/connectivity/lan/discovery/src/IDR/LAN/Socket.hsc.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
