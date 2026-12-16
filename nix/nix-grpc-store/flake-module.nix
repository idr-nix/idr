top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/access.nix
    ./checks/standalone.nix
    ./checks/farm.nix
    ./checks/tunnel.nix
  ];

  flake.modules = {
    service = {
      nix-grpc-store = lib.modules.importApply ./service-module.nix top;
      nix-grpc-store-farm = lib.modules.importApply ./farm.nix top;
    };
    nixos.nix-grpc-store = lib.modules.importApply ./nixos-module.nix top;
  };

  # The packages on the systems that nix-grpc-store supports: the service
  # modules are for Linux, the clients and the daemon also for macOS.
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux" "aarch64-darwin"]) (let
      packages = import ./packages.nix {
        inherit lib pkgs;
        source = top.inputs.nix-grpc-store;
      };
    in {
      idr.packages = {
        # Built from the flake's nix-grpc-store input, so that evaluation
        # reads upstream's packaging and flags without building anything:
        # the update moves the input to upstream's newest release.
        nix-grpc-store = {
          package = packages.server;
          update = lib.getExe (pkgs.writers.writeNuBin "update-nix-grpc-store" {
            makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.git pkgs.nix])];
          } (builtins.readFile ./update.nu));
        };
        # niks3 with the farm API and the logs of failed builds.
        niks3 = {
          package = packages.niks3;
          update = pkgs.writeShellScript "update-niks3" ''
            exec ${lib.getExe pkgs.nix-update} --flake niks3 \
              --override-filename nix/nix-grpc-store/niks3.nix
          '';
        };
      };
      packages = {
        nix-grpc-store-plugin = packages.plugin;
        # Nix with the plugin, as `nix-grpc`, for development shells and CI.
        nix-grpc = packages.nix-grpc;
        # nix, nix-eval-jobs and nix-fast-build that load the plugin, for a
        # development shell, where they take the place of its Nix.
        nix-grpc-tools = packages.tools;
        # The profiles' command with nix-grpc, for a machine without
        # idr.nix-grpc-store.client; `withProfiles` gives it profiles.
        nix-grpc-store-cli = pkgs.callPackage ./cli-package.nix {
          inherit (top.self.packages.${system}) idr-oidc-login;
          nix = packages.nix-grpc;
          nixCommand = "nix-grpc";
        };
      };
    });

  idr.reminders = {
    nix-grpc-store-version = {
      description = ''
        Check for a newer nix-grpc-store release and for nixpkgs packaging it.

        Compare https://github.com/Mic92/nix-grpc-store/releases with the
        nix-grpc-store input in flake.nix. Read the release notes
        for upgrade order, flags and niks3 requirements, then run
        `idr-update-packages nix-grpc-store`. Compare what changed in
        upstream's nixos/ directory (client.nix, common.nix,
        daemon-unit.nix, server.nix and lb.nix) with nix/nix-grpc-store, and
        where its client looks for credentials and what it and the daemon
        say when they refuse (src/client/store.cc, src/daemon/auth.cc and
        src/daemon/dispatcher.cc) with `discovered` and `classify` in
        cli.nu, which `nix-grpc-store doctor` reports by. Update the
        README, and run the nix-grpc-store checks. Use nixpkgs' package
        once it has one built from the same release.
      '';
      lastReviewedAt = 1796428800; # 2026-12-05 UTC
      reviewIntervalSec = 90 * 24 * 60 * 60;
    };
    nix-grpc-store-niks3 = {
      description = ''
        Check whether nixpkgs' niks3 is 1.19.0 or newer.

        nix/nix-grpc-store/niks3.nix builds 1.19.0 from nixpkgs' packaging
        of an older release, for the logs of failed builds that
        nix-grpc-store uploads. Once nixpkgs has it, use `pkgs.niks3` in
        nix/nix-grpc-store/packages.nix and remove niks3.nix with its
        idr.packages entry, unless niks3.nix still applies the patch of
        the reminder nix-grpc-store-niks3-store-root.
      '';
      lastReviewedAt = 1796601600; # 2026-12-07 UTC
      reviewIntervalSec = 90 * 24 * 60 * 60;
    };
    nix-grpc-store-min-free = {
      description = ''
        Check whether nix-grpc-daemon measures `--min-free` on the file
        system of the real store directory of its backend store.

        Upstream takes the free space of `/nix/store` (`Coordinator::tick` in
        src/daemon/coordinator.cc), while a builder behind a daemon of
        modules.service.nix-daemon keeps its paths under that daemon's root,
        often a dataset of its own. nix/nix-grpc-store/nix-grpc-store-min-free.patch
        measures the backend store's `realStoreDir` instead. Once upstream
        does that, or `idr-update-packages nix-grpc-store` finds that the
        patch no longer applies, drop it from `server` in
        nix/nix-grpc-store/packages.nix, or port it, and run the
        nix-grpc-store-standalone check, which fills a daemon's root.
      '';
      lastReviewedAt = 1796947200; # 2026-12-11 UTC
      reviewIntervalSec = 90 * 24 * 60 * 60;
    };
    nix-grpc-store-niks3-store-root = {
      description = ''
        Check whether niks3's client reads store paths and build logs under
        the `root` of the store that NIX_REMOTE names.

        A builder behind a daemon of modules.service.nix-daemon has its
        paths under that daemon's root, and its `niks3 push` reads them
        there only with nix/nix-grpc-store/niks3-store-root.patch. Look in
        https://github.com/Mic92/niks3 at client/nar.go, client/listing.go
        and client/buildlog.go. Once upstream does it, drop the patch from
        niks3.nix, and run the nix-grpc-store-farm and nix-grpc-store-tunnel
        checks, whose builders publish from such a daemon.
      '';
      lastReviewedAt = 1796947200; # 2026-12-11 UTC
      reviewIntervalSec = 90 * 24 * 60 * 60;
    };
  };
}
