top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./lan/flake-module.nix
    ./server/flake-module.nix
    ./checks/relay.nix
    ./datagram/checks/datagram.nix
    ./nats/checks/rendezvous.nix
    ./portmap/check.nix
    ./turn/check/default.nix
  ];
  flake.modules.nixos.connectivity = lib.modules.importApply ./nixos-module.nix top;

  idr.reminders.libplum-release = {
    description = ''
      Check for a libplum release after 0.6.0 containing the LAN input
      validation and memory safety fixes in 08f17499. Replace the snapshot
      in nix/connectivity/portmap/libplum.nix with that release or nixpkgs'
      static build, update the package script and run connectivity-portmap.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }: let
    haskellPackages = pkgs.callPackage ../haskell/package-set.nix {};
    local = {
      idr-connectivity = {
        directory = ".";
        package = pkgs.callPackage ./. {};
      };
      idr-portmap = {
        directory = "portmap";
        package = pkgs.callPackage ./portmap {};
      };
      idr-underlay = {
        directory = "physical";
        package = pkgs.callPackage ./physical {};
      };
      idr-datagram = {
        directory = "datagram";
        package = haskellPackages.idr-datagram;
      };
      idr-rendezvous = {
        directory = "nats";
        package = haskellPackages.idr-rendezvous;
      };
      idr-turn = {
        directory = "turn";
        package = haskellPackages.idr-turn;
      };
    };
  in
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages =
        lib.mapAttrs (name: entry: {
          inherit (entry) package;
          update = pkgs.writers.writeNu "update-${name}" ''
            cd nix/connectivity/${entry.directory}
            let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
            $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
          '';
        })
        local
        // {
          libplum = {
            package = pkgs.callPackage ./portmap/libplum.nix {};
            update = pkgs.writers.writeNu "update-libplum" ''
              exec ${lib.getExe pkgs.nix-update} --flake libplum --version=branch
            '';
          };
        };
    };
}
