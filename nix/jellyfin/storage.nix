# State, media and placement of a Jellyfin instance.
top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.systemd.lib) escapeSystemdExecArgs;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.jellyfin;
  inherit (cfg.runtime) instance;
  unit = config.systemd.unitName;
  shared = cfg.ha != null;
  storage = "${unit}-storage";
  attach = "${storage}-ceph-${
    if shared
    then cfg.ha.client
    else ""
  }-attach";
  mount = "/srv/${instance}";

  # systemd's path lists have no escape for quotes, and treat backslashes
  # differently from one setting to the next. BindPaths= separates source and
  # destination at a colon even inside quotes.
  hostPath =
    types.addCheck types.externalPath (path:
      !(lib.any (character: lib.hasInfix character path) ["\"" "\\" "\n" ":"])
      && lib.all (part: !(lib.elem part ["" "." ".."])) (lib.tail (lib.splitString "/" path)))
    // {description = "absolute path outside the Nix store, without quotes, backslashes, newlines, colons, dot components, empty components or a trailing slash";};
  within = outer: inner: outer == inner || lib.hasPrefix "${outer}/" inner;
  # Quotes keep spaces in a path from separating list entries.
  quote = path: "\"${lib.replaceStrings ["%"] ["%%"] path}\"";

  media = lib.attrValues cfg.media;
  mediaPaths = map (directory: directory.path) media;
  bind = readOnly: map (directory: quote directory.path) (lib.filter (directory: directory.readOnly == readOnly) media);
  mountOf = directory:
    if directory.requiredMount == true
    then directory.path
    else directory.requiredMount;
  requiredMounts = lib.unique (lib.optional shared mount ++ lib.filter (path: path != null) (map mountOf media));
  reserved = [
    (
      if shared
      then mount
      else cfg.stateRoot
    )
    cfg.runtime.cache
    cfg.runtime.directory
  ];
in {
  _class = "service";

  options.idr.jellyfin = {
    ha = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          client = mkOption {
            type = types.nonEmptyStr;
            description = "Ceph client configured in services.storage.";
          };
          image = mkOption {
            type = types.nonEmptyStr;
            description = "Exclusive RBD pool/image for Jellyfin's databases, configuration, plugins and metadata.";
          };
          user = mkOption {
            type = types.strMatching "[A-Za-z_][A-Za-z0-9_.-]*";
            description = "Existing system account with the same UID and primary GID on every candidate.";
          };
        };
      });
      default = null;
      description = ''
        Run one active instance on the mesh with exclusive Ceph RBD storage.
        Provide the media directories at the same paths on every candidate.
        Raise idr.mesh.singleton.healthTimeoutSeconds before an upgrade whose
        database migration takes longer.
      '';
    };
    media = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          path = mkOption {
            type = hostPath;
            description = ''
              Existing host directory, available to Jellyfin at the same path.
              Its ownership and permissions stay as they are. Grant access
              through a group in
              systemd.service.serviceConfig.SupplementaryGroups, for example.
            '';
          };
          readOnly = mkOption {
            type = types.bool;
            default = true;
            description = "Prevent Jellyfin from changing the directory. Disable to delete media or save metadata and subtitles next to it.";
          };
          requiredMount = mkOption {
            type = types.nullOr (types.either (types.enum [true]) hostPath);
            default = null;
            example = "/srv/media";
            description = ''
              Mount point that must be mounted before Jellyfin starts, or true
              if it is the directory itself. Set it for media on a separate
              filesystem, so that Jellyfin never scans the empty directory
              underneath and drops the library's items.
            '';
          };
        };
      });
      default = {};
      example = {
        films.path = "/srv/media/films";
        recordings = {
          path = "/srv/media/recordings";
          readOnly = false;
          requiredMount = "/srv/media";
        };
      };
      description = "Host directories with media, keyed by a name of your choice. Add them to libraries in Jellyfin.";
    };
    stateRoot = mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      description = "Directory of all of Jellyfin's persistent state.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = shared == config.idr.mesh.singleton.enable && (!shared || config.idr.mesh.enable);
          message = "Use idr.jellyfin.ha on ${unit} for a mesh singleton with shared storage, and enable idr.mesh with it.";
        }
        {
          assertion = shared || (config.idr.dataDirs.default.path or null) != null;
          message = "Give Jellyfin ${unit} an idr.dataDirs.default.path for its state, or use idr.jellyfin.ha.";
        }
        {
          assertion = lib.allUnique mediaPaths;
          message = "Declare each path in idr.jellyfin.media on ${unit} only once.";
        }
        {
          assertion = lib.all (path: lib.all (other: !(within path other || within other path)) reserved) mediaPaths;
          message = "Keep idr.jellyfin.media on ${unit} apart from Jellyfin's own directories: ${lib.concatStringsSep ", " reserved}.";
        }
        {
          assertion = lib.all (directory: directory.requiredMount == null || within (mountOf directory) directory.path) media;
          message = "Set requiredMount in idr.jellyfin.media on ${unit} to a mount point that contains the directory.";
        }
      ];

      idr.jellyfin.stateRoot =
        if shared
        then "${mount}/data"
        else "/var/lib/${instance}";

      systemd.service = {
        unitConfig.RequiresMountsFor = map quote mediaPaths;
        serviceConfig =
          {
            DynamicUser = !shared;
            User =
              if shared
              then cfg.ha.user
              else "jellyfin-${top.idr-lib.shortHash 16 unit}";
            BindReadOnlyPaths = bind true;
            BindPaths = bind false;
            # Inspect the host's mounts, outside the unit's mount namespace.
            ExecStartPre = lib.mkBefore (
              map (path: "+${pkgs.util-linux}/bin/mountpoint ${escapeSystemdExecArgs [path]}") requiredMounts
              ++ lib.optional shared "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${escapeSystemdExecArgs [cfg.ha.user cfg.stateRoot]}"
            );
          }
          // lib.optionalAttrs (!shared) {
            StateDirectory = instance;
            StateDirectoryMode = "0700";
          };
      };
    }
    (lib.mkIf (lib.any (path: lib.any (home: within home path) ["/home" "/root" "/run/user"]) mediaPaths) {
      # The preset's ProtectHome = true would also hide the media bound below
      # these directories. Yield to the service's own setting.
      systemd.service.serviceConfig.ProtectHome = lib.mkOverride 900 "tmpfs";
    })
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = lib.mkIf (!shared) "/var/lib/private/${instance}";
    })
    (lib.mkIf shared {
      idr.mesh.singleton = {
        enable = true;
        units = [storage attach];
        # The lease's readiness clock starts before RBD attachment. Allow
        # its full 180 seconds, then 120 for migrations and health checks.
        healthTimeoutSeconds = lib.mkDefault 300;
      };
      services.storage = {
        imports = [top.self.modules.service.mesh];
        idr.ceph-client.${cfg.ha.client}.rbd.maps.${cfg.ha.image}.mount.path = mount;
      };
      systemd.service = {
        wants = ["${storage}.service"];
        after = ["${storage}.service" "${attach}.service"];
        partOf = ["${attach}.service"];
        serviceConfig.ReadWritePaths = [mount];
      };
    })
  ];
}
