{
  config,
  lib,
  pkgs,
  top,
  needsTransfer,
  ...
}: let
  inherit (lib) mkOption types;
  unit = config.systemd.unitName;
  workerDaemon = import ../lib/worker-daemon.nix;
  c = config.idr.containerd;
  cfg = c.nixSnapshotter;
  isolated = c.isolation != null;
  snapshotterService = settings: let
    daemon = workerDaemon isolated settings;
  in
    top.idr-lib.hardening.service (daemon
      // {
        DynamicUser = false;
        CapabilityBoundingSet =
          if isolated
          # The launcher joins the worker and hands it a socket. It neither
          # makes ID maps nor stops a predecessor in another cgroup.
          then lib.subtractLists ["CAP_SETUID" "CAP_DAC_OVERRIDE" "CAP_KILL"] daemon.CapabilityBoundingSet
          # Local Nix can remount the store in its own mount namespace.
          else ["CAP_CHOWN" "CAP_DAC_OVERRIDE" "CAP_FOWNER" "CAP_SYS_ADMIN"];
        ProtectSystem = "strict";
        ReadWritePaths = lib.optionals (!isolated) ["/nix/var/nix" builtins.storeDir];
        ProtectControlGroups = true;
        RestrictNamespaces =
          if isolated
          then "user mnt ipc uts pid"
          else "mnt";
        SystemCallFilter = ["@system-service" "@mount" "~@keyring" "~pivot_root" "~userfaultfd"];
      });
  service = "${unit}-nix-snapshotter.service";
  directory = "idr-nix-${builtins.substring 0 24 (builtins.hashString "sha256" unit)}";
  root = "${c.paths.root}/io.containerd.snapshotter.v1.nix";
  transfer = "io.containerd.transfer.v1.local";
  cri = "io.containerd.cri.v1.images";
  # Only register a local closure, without access to builders or caches.
  builder = pkgs.writers.writeNu "pin-snapshot-closure" ''
    def main [link: path, closure: path] {
      if $closure !~ '^/nix/store/[a-z0-9]{32}-closure-info$' or not ($closure | path join store-paths | path exists) {
        error make {msg: "Expected a local closureInfo output"}
      }
      mkdir ($link | path dirname)
      ^${pkgs.nix}/bin/nix-store --option substitute false --option max-jobs 0 --option builders "" --add-root $link --realise $closure
    }
  '';
  settings = (pkgs.formats.toml {}).generate "nix-snapshotter.toml" {
    inherit root;
    address = cfg.socket;
    external_builder = "${builder}";
    image_service = {
      enable = cfg.imageService;
      containerd_address = c.paths.socket;
    };
  };
  cache = cfg.cache;
  netrc = cache.netrcFile or null;
  # The image service uses nix-store --realise on a cache miss. Its
  # external_builder setting applies only to the snapshotter. Copy a
  # signed archive closure directly, with no derivation or build fallback.
  substitute = pkgs.writers.writeNuBin "nix-store" {} ''
    def --wrapped main [...args: string] {
      if ($args | length) != 2 or $args.0 != "--realise" or $args.1 !~ '^/nix/store/[a-z0-9]{32}-nix-image[.]tar$' {
        error make {msg: "Expected an immutable Nix image archive path"}
      }
      ^${pkgs.nix}/bin/nix --extra-experimental-features nix-command copy --from $env.IDR_CACHE --option require-sigs true --option secret-key-files "" --option trusted-public-keys $env.IDR_KEYS --option netrc-file $env.IDR_NETRC $args.1
    }
  '';
in {
  options.idr.containerd = {
    imageServiceEndpoint = mkOption {
      type = types.str;
      readOnly = true;
      default =
        "unix://"
        + (
          if cfg.imageService
          then cfg.socket
          else c.paths.socket
        );
      defaultText = lib.literalMD "The runtime socket, or the selected Nix image service.";
      description = "The kubelet imageServiceEndpoint for this instance when CRI is enabled.";
    };
    nixSnapshotter = {
      enable = lib.mkEnableOption "shared Nix store snapshots on a runtime where all image producers and clients are trusted";
      package = lib.mkPackageOption top.self.packages.${pkgs.stdenv.hostPlatform.system} "nix-snapshotter" {
        pkgsText = "inputs.idr.packages.\${system}";
      };
      socket = mkOption {
        type = types.externalPath;
        readOnly = true;
        default = "/run/${directory}/snapshotter.sock";
        defaultText = lib.literalMD "A private socket derived from the full runtime unit name.";
        description = "Socket of this runtime's Nix snapshotter.";
      };
      imageService = mkOption {
        type = types.bool;
        default = cfg.cache != null;
        defaultText = lib.literalMD "Enabled when a cache is configured.";
        description = "Use the trusted image proxy for CRI image requests.";
      };
      cache = mkOption {
        default = null;
        description = "Signed binary cache for on-demand Nix image closures. Only enable for trusted workloads.";
        type = types.nullOr (types.submodule {
          options = {
            url = mkOption {
              type = types.strMatching "(https://[^@?# ]+|http://127[.]0[.]0[.]1:[0-9]+)";
              description = "Cache base URL accessible to the runtime.";
            };
            publicKeys = mkOption {
              type = types.nonEmptyListOf types.nonEmptyStr;
              description = "Nix signing keys trusted for this runtime's cache. Anyone who controls a signing key can supply paths for the machine's store.";
            };
            netrcFile = mkOption {
              # A literal Nix path would be copied while resolving the secret,
              # before the assertion on its final runtime path.
              type = types.nullOr (types.addCheck top.idr-lib.types.secret (s: !builtins.isPath (s.path or null)));
              default = null;
              description = "Runtime netrc file for authenticated HTTPS reads.";
            };
          };
        });
      };
      images = mkOption {
        default = {};
        description = "Shared-store images by containerd namespace and immutable reference. Only trusted Nix inputs may supply their closures.";
        type = types.attrsOf (types.attrsOf (types.addCheck types.package (image: image ? idrImageClosure)));
      };
    };
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable || cfg.images == {};
          message = "containerd-images (${unit}): enable nixSnapshotter only for a runtime with trusted images.";
        }
        {
          assertion = !cfg.imageService || (cfg.enable && c.cri.enable);
          message = "containerd-images (${unit}): the Nix image service requires nixSnapshotter and CRI.";
        }
        {
          assertion = cache == null || cfg.imageService;
          message = "containerd-images (${unit}): the on-demand cache requires the snapshotter image service.";
        }
        {
          assertion = netrc == null || (types.externalPath.check netrc.path && !(lib.hasPrefix "${builtins.storeDir}/" netrc.path));
          message = "containerd-images (${unit}): cache.netrcFile must be a runtime secret outside the Nix store.";
        }
      ];
    }
    (lib.mkIf cfg.enable {
      idr.containerd.package = lib.mkDefault (pkgs.callPackage ./containerd.nix {});
      idr.containerd.transferSnapshotters = lib.optional needsTransfer "nix";
      idr.containerd.images = cfg.images;
      idr.containerd.allowUndeclaredRegistries = lib.mkDefault false;
      idr.network.units = lib.optional (cache != null) "nix-snapshotter";
      idr.secrets-used = lib.optional (netrc != null) netrc;
      idr.containerd.settings = {
        proxy_plugins.nix =
          {
            type = "snapshot";
            address = cfg.socket;
          }
          # For a Pod with a user namespace of its own, the runc adapter
          # maps both the layers and the store paths.
          # Without the capability, containerd changes their owners instead,
          # which the read-only store paths refuse.
          // lib.optionalAttrs (c.isolation != null || cfg.hostHandlers != []) {capabilities = ["remap-ids"];};
        plugins.${cri} = lib.mkIf c.cri.enable {
          snapshotter = lib.mkDefault "nix";
        };
        plugins.${transfer}.unpack_config = lib.mkIf (!c.cri.enable) (lib.mkDefault [
          {
            platform = "linux";
            snapshotter = "nix";
            differ = "walking";
          }
          {
            platform = "linux";
            snapshotter = "overlayfs";
            differ = "walking";
            optional = true;
          }
        ]);
      };
      systemd.service = {
        # Containerd reconnects to the proxy. Propagating its restart would
        # race the shared-mount check against the daemon's new namespace.
        wants = [service];
        after = [service];
        serviceConfig.ExecStartPre = ["${pkgs.systemd}/bin/systemctl is-active --quiet ${service}"];
      };
      systemd.services.images = {
        requires = [service];
        after = [service];
      };
      systemd.services.nix-snapshotter = {
        description = "Nix snapshots for ${unit}";
        stopIfChanged = false;
        unitConfig.RequiresMountsFor = [c.paths.root];
        unitConfig.StopWhenUnneeded = true;
        path = lib.optional (cache != null) substitute;
        environment =
          {
            NIX_REMOTE =
              if c.isolation == null
              then "local"
              else "daemon";
            NIX_CACHE_HOME = lib.mkIf (!isolated && cache != null) "/run/${directory}/nix";
          }
          // lib.optionalAttrs (cache != null) {
            IDR_CACHE = cache.url;
            IDR_KEYS = lib.concatStringsSep " " cache.publicKeys;
            IDR_NETRC =
              if netrc == null
              then "/dev/null"
              else toString netrc.path;
          };
        serviceConfig = snapshotterService {
          User = lib.mkIf (!isolated) "root";
          StateDirectory = lib.mkIf (c.isolation == null) unit;
          StateDirectoryMode = "0700";
          RuntimeDirectory = lib.mkIf (c.isolation == null) directory;
          RuntimeDirectoryMode = "0700";
          PrivateNetwork = lib.mkIf (cache == null) true;
          RestrictAddressFamilies = ["AF_UNIX"] ++ lib.optionals (cache != null) ["AF_INET" "AF_INET6"];
          # The overlay upper directory supplies the mode of / in the container.
          UMask = "0022";
          Restart = "on-failure";
          # In a worker with a user namespace the snapshotter runs as the
          # worker's root and asks the Nix daemon for its roots.
          ExecStart = lib.escapeShellArgs (lib.optionals (c.isolation != null) (c.isolation.launcher "snapshotter") ++ ["${cfg.package}/bin/nix-snapshotter" "--config" "${settings}"]);
        };
      };
    })
  ];
}
