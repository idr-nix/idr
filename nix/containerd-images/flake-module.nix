top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.containerdImages.buildImage = import ./build-image.nix;
  flake.containerdImages.withRepoDigest = archive: archive // {idrWithRepoDigest = true;};
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.containerd-nix-images = {
        package = pkgs.callPackage ./containerd.nix {};
        update = pkgs.writers.writeNu "update-containerd-nix-images" ''
          ^nix flake update nixpkgs
        '';
      };
      idr.packages.nix-snapshotter = {
        package = pkgs.nix-snapshotter.overrideAttrs (old: {
          # Closing the read transaction must preserve a failed GC root
          # registration. Otherwise containerd commits an unpinned layer
          # and never asks the snapshotter to prepare it again.
          postPatch =
            (old.postPatch or "")
            + ''
              # Both Nix label formats prepare an overlay before pinning.
              # A failed Prepare leaves containerd unaware of that overlay.
              substituteInPlace pkg/nix/snapshotter.go \
                --replace-fail 'err = t.Rollback()' 'if closeErr := t.Rollback(); err == nil { err = closeErr }' \
                --replace-fail 'return mounts, err' 'if err != nil {
                  if cleanup := o.Remove(context.WithoutCancel(ctx), key); cleanup != nil {
                    log.G(ctx).WithError(cleanup).Warn("Failed to remove unpinned snapshot")
                  }
                  return nil, err
                }
                return mounts, nil'
              # The bind-mount fixture uses fictitious store paths. Give it
              # a test builder too, as the GC root fixture already does.
              substituteInPlace pkg/nix/snapshotter_test.go \
                --replace-fail 'newSnapshotterWithOpts()' \
                  'newSnapshotterWithOpts(WithNixBuilder(func(context.Context, string, string) error { return nil }))'
            '';
        });
        update = pkgs.writers.writeNu "update-nix-snapshotter" ''
          ^nix flake update nixpkgs
        '';
      };
    };
  idr.reminders.nix-snapshotter-pins = {
    description = ''
      Check whether nix-snapshotter propagates a failed GC root registration
      and removes the failed snapshot. Once it does, return the package
      default to nixpkgs, remove the package override and run
      containerd-images-shared with its interrupted import.
    '';
    lastReviewedAt = 1798620659;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  idr.reminders.containerd-image-submounts = {
    description = ''
      Check whether containerd's fsview handles image submounts when resolving
      users and groups. Once it does, remove containerd-images/containerd.nix
      and its package entry and default. Run kubernetes-node-physical with a shared
      image that has a regular store file and an image-local group.
    '';
    lastReviewedAt = 1798527276;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  idr.reminders.nix-snapshotter-image-builder = {
    description = ''
      Check whether nix-snapshotter passes external_builder to the CRI
      image service as well as to snapshot preparation. When it does,
      handle archive misses directly in that builder and remove the
      nix-store command on the proxy's PATH in containerd-images/snapshotter.nix.
      Verify signed and unsigned pulls in containerd-images-shared.
    '';
    lastReviewedAt = 1797297498;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  idr.reminders.nix-snapshotter-remap-ids = {
    description = ''
      Check whether nix-snapshotter and containerd together map both the
      overlay and the read-only store binds with remap-ids. In containerd
      2.4.1 mount_linux.go returns after making a bind read-only, before
      applying uidmap and gidmap. When both work upstream, remove hostSnapshot
      and hostHandlers, keep remap-ids, and run containerd-images-shared with
      the stock shim. The isolated worker still needs its slot views.
    '';
    lastReviewedAt = 1798194506;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  flake.modules.service.containerd-images = lib.modules.importApply ./service-module.nix top;
  # A modular service's systemd definitions are deferred. Only the host
  # knows whether the daemon is enabled and which targets start it.
  flake.modules.nixos.containerd-images = {config, ...}: let
    units = top.idr-lib.concatMapServices (unit: service: let
      daemon = config.systemd.services.${unit};
      targets = lib.filter (lib.hasSuffix ".target") (daemon.wantedBy ++ daemon.requiredBy);
      helper = service.idr.containerd.imagesReadyUnit;
      name = lib.removeSuffix ".service" helper;
    in
      lib.optional (service ? idr.containerd.imagesReadyUnit) {
        # NixOS starts active targets on a switch, but skips failed
        # services. Keep a target alive with a manual daemon even when
        # the importer failed, so the next switch retries and waits.
        targets.${name} = lib.mkIf (targets == [] && daemon.enable) {
          wantedBy = ["${unit}.service"];
          bindsTo = ["${unit}.service"];
          wants = [helper];
          after = ["${unit}.service" helper];
        };
        services = {
          ${name} = {
            inherit (daemon) enable;
            wantedBy = targets;
            # Wait for image readiness after a proxy change even when the
            # running daemon has no startup target.
            restartTriggers =
              lib.optional service.idr.containerd.nixSnapshotter.enable
              config.systemd.units."${unit}-nix-snapshotter.service".unit;
          };
          "${unit}-nix-snapshotter" = lib.mkIf service.idr.containerd.nixSnapshotter.enable {
            inherit (daemon) enable;
          };
        };
      })
    config.system.services;
    # An untrusted client cannot choose the keys the daemon checks. Give
    # each isolated snapshotter a private socket to the same store, so
    # neither other workers nor the machine's users gain its cache keys.
    caches = top.idr-lib.concatMapServices (unit: service: let
      c = service.idr.containerd;
      name = "${unit}-nix-cache";
      group = "idr-img-${top.idr-lib.shortHash 20 unit}";
      socket = "/run/${group}.sock";
      inherit (config.systemd.services.${unit}) enable;
      settings = {
        # The socket admits the snapshotter by group. Its worker UID
        # need not have a name, and is never a trusted Nix client.
        allowed-users = "*";
        trusted-users = "";
        require-sigs = "true";
        secret-key-files = "";
        trusted-public-keys = lib.concatStringsSep " " c.nixSnapshotter.cache.publicKeys;
      };
    in
      lib.optional (service ? idr.containerd.nixSnapshotter && c.nixSnapshotter.enable && c.nixSnapshotter.cache != null && c.isolation != null) {
        group = {
          name = group;
          owner = "Image cache of ${unit}";
        };
        sockets.${name} = {
          inherit enable;
          listenStreams = [socket];
          socketConfig = {
            SocketGroup = group;
            SocketMode = "0660";
            FileDescriptorName = "nix-daemon.socket";
            RemoveOnStop = true;
          };
        };
        services = {
          "${unit}-nix-snapshotter" = {
            requires = ["${name}.socket"];
            after = ["${name}.socket"];
            environment.NIX_DAEMON_SOCKET_PATH = socket;
            serviceConfig.SupplementaryGroups = [group];
          };
          ${name} = {
            inherit enable;
            description = "Add signed image paths for ${unit} to the Nix store";
            requires = ["${name}.socket"];
            after = ["${name}.socket"];
            stopIfChanged = false;
            environment.NIX_REMOTE = "local";
            # A read-only store stays read-only through ReadWritePaths.
            # LocalStore remounts it inside its own mount namespace.
            serviceConfig = top.idr-lib.hardening.service {
              DynamicUser = false;
              User = "root";
              PrivateNetwork = true;
              RestrictAddressFamilies = ["AF_UNIX"];
              ReadWritePaths = ["/nix/var/nix" builtins.storeDir];
              RestrictNamespaces = "mnt";
              CapabilityBoundingSet = ["CAP_SYS_ADMIN"];
              SystemCallFilter = top.idr-lib.hardening.systemCallFilter ++ ["@chown" "unshare" "mount"];
              KillMode = "process";
              ExecStart = lib.escapeShellArgs (
                ["${config.nix.package}/bin/nix-daemon" "--daemon"]
                ++ lib.concatLists (lib.mapAttrsToList (key: value: ["--option" key value]) settings)
              );
            };
          };
        };
      })
    config.system.services;
  in {
    imports = [top.self.modules.nixos.private-groups];
    idr.privateGroups = map (cache: cache.group) caches;
    systemd.targets = lib.mkMerge (map (unit: unit.targets) units);
    systemd.services = lib.mkMerge (map (unit: unit.services) (units ++ caches));
    systemd.sockets = lib.mkMerge (map (cache: cache.sockets) caches);
  };
}
