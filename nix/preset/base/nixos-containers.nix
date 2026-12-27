top: moduleArgs @ {
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.idr.preset;
  hostSSHKeyPaths = config.sops.age.sshKeyPaths;
  # A reference can be an alias or a generator input without a source.
  # Match the file the consumer reads, independently of its declared name.
  localFiles = config.idr.secrets-local-files;
  inheritable = secret:
    !(lib.elem (toString secret.path) localFiles)
    && lib.all inheritable (top.idr-lib.secretInputs (secret.source or {}));
  inheritedSecrets = lib.filterAttrs (_: inheritable) config.idr.secrets;
  reloadable = container: container.privateUsers == "no" && !container.privateNetwork;
  containers = lib.filterAttrs (_: reloadable) config.containers;
  journalRoot = "/var/log/idr-containers";
  journalDirs = lib.mapAttrs (name: _: "${journalRoot}/${name}") config.containers;
  # A container observes changes at its own deployments. Keep its history
  # outside both the container root and the host's own secret history.
  history = container:
    if container.flake == null
    then container.config.idr.secrets-history-directory or null
    else null;
  historyDir = name: "/var/lib/nixos/idr-container-secrets/${name}";
  # Machines may share a host name, not an identifier.
  machineId = name: builtins.substring 0 32 (builtins.hashString "sha256" "idr.nixos-container:${lib.defaultTo config.networking.hostName (cfg.base.id or null)}:${name}");
in {
  options.idr.preset.base = {
    reloadContainersWhenPossible = lib.mkOption {
      description = ''
        See https://github.com/NixOS/nixpkgs/pull/307951
      '';
      type = lib.types.bool;
      default = true;
    };
  };
  options.containers = lib.mkOption {
    # "description" field intentionally skipped, otherwise it will conflict with upstream NixOS containers module.
    type = lib.types.attrsOf (lib.types.submodule ({
      config,
      name,
      lib,
      ...
    }: {
      config = lib.optionalAttrs cfg.base.enable {
        autoStart = lib.mkDefault true;
        timeoutStartSec = lib.mkIf (cfg.base.reloadContainersWhenPossible && reloadable config) (lib.mkDefault "5min");
        bindMounts = let
          idmap = lib.optionalString (config.privateUsers != "no") ":idmap";
          # They decrypt the host's secrets, which a flake's system does not inherit.
          sshKeyPaths = lib.optionals (config.flake == null) hostSSHKeyPaths;
        in
          lib.listToAttrs (map (path:
            lib.nameValuePair "${path}${idmap}" {
              isReadOnly = true;
              hostPath = path;
            })
          sshKeyPaths)
          // lib.optionalAttrs (history config != null) {
            "${history config}${idmap}" = {
              hostPath = historyDir name;
              isReadOnly = false;
            };
          }
          // {
            "/var/log/journal${idmap}" = {
              hostPath = journalDirs.${name};
              isReadOnly = false;
            };
          };
        privateUsers = lib.mkDefault "no";
        specialArgs = {inherit (top) inputs;};
        # nspawn uses the UUID only if the root has no machine ID. The
        # journal then reuses its directory when the host resets that root.
        extraFlags = lib.mkBefore ["--link-journal=no" "--uuid=${machineId name}"];
        config = lib.mkIf (config.flake == null) ({
          config,
          lib,
          pkgs,
          ...
        }: let
          accounts = lib.catAttrs "name" (lib.filter (user: user.enable) (lib.attrValues config.users.users));
        in {
          imports = builtins.attrValues top.inputs.idr.modules.nixos;

          idr.secrets-sops-groups = moduleArgs.config.idr.secrets-sops-groups;
          users.groups =
            lib.optionalAttrs (moduleArgs.options ? sops)
            (lib.concatMapAttrs (name: secret:
              lib.optionalAttrs (secret.group != null && !(moduleArgs.config.idr.secrets-sops-groups ? ${name})) {
                ${secret.group} = {};
              })
            moduleArgs.config.sops.secrets);

          sops.age.sshKeyPaths = lib.mkDefault hostSSHKeyPaths;

          sops.secrets = lib.optionalAttrs (moduleArgs.options ? sops) (lib.mapAttrs (name: secret: let
              unitExists = unit: let
                templateParts = builtins.match "([^@]+)@.+(\\.[^.]+)" unit;
              in
                lib.hasAttr unit config.systemd.units
                || (templateParts
                  != null
                  && lib.hasAttr (lib.concatStringsSep "@" templateParts) config.systemd.units);
            in {
              inherit
                (secret)
                name
                key
                sopsFile
                group
                mode
                format
                uid
                gid
                neededForUsers
                ;
              # One unknown owner fails the installation of every secret. For
              # an account that only the host has, root owns the file.
              owner = lib.mkIf (secret.owner == null || lib.elem secret.owner accounts) secret.owner;
              restartUnits = builtins.filter unitExists secret.restartUnits;
              reloadUnits = builtins.filter unitExists secret.reloadUnits;
            })
            moduleArgs.config.sops.secrets);

          idr.secrets = inheritedSecrets;

          idr.preset.base.enable = lib.mkDefault true;

          system.stateVersion = lib.mkDefault moduleArgs.config.system.stateVersion;

          systemd.services.logrotate.serviceConfig.PrivateNetwork = lib.mkOverride 51 false;
        });
      };
    }));
  };

  config = lib.mkIf cfg.base.enable (lib.mkMerge [
    {
      systemd.tmpfiles.settings.idr-container-secrets = lib.mapAttrs' (name: container:
        lib.nameValuePair (historyDir name) (
          if history container == null
          then {R = {};}
          else {d.mode = "0700";}
        ))
      config.containers;
      # Keep containers running during activation and restart them afterwards.
      systemd.services = lib.mapAttrs' (name: _:
        lib.nameValuePair "container@${name}" {stopIfChanged = false;})
      config.containers;
    }

    (lib.mkIf (journalDirs != {}) {
      fileSystems.${journalRoot} = {
        device = journalRoot;
        fsType = "none";
        # The collector can read files that the container cannot. A symlink
        # in a guest-writable directory must not bring those into its stream.
        options = ["bind" "nosymfollow"];
      };
      systemd.tmpfiles.settings.idr-container-journals = lib.mapAttrs' (_: directory:
        lib.nameValuePair directory {
          d = {
            mode = "2755";
            user = "root";
            group = "systemd-journal";
          };
        })
      journalDirs;
    })

    (lib.optionalAttrs (moduleArgs.options ? idr.alloy.containerJournals) {
      idr.alloy.containerJournals = journalDirs;
    })

    # A source of each container includes its host unit and process profiles.
    (lib.optionalAttrs (moduleArgs.options ? idr.telemetry) {
      idr.telemetry.sources = lib.mapAttrs' (name: _:
        lib.nameValuePair "container-${name}" {units = ["container@${name}.service"];})
      config.containers;
    })

    (lib.mkIf cfg.base.reloadContainersWhenPossible {
      systemd.services =
        lib.concatMapAttrs (name: _: let
          containerFile = config.environment.etc."nixos-containers/${name}.conf";
          runtimeConfig = lib.concatStringsSep "\n" (builtins.filter
            (line: !(lib.hasPrefix "SYSTEM_PATH=" line || lib.hasPrefix "FLAKE=" line))
            (lib.splitString "\n" containerFile.text));
        in {
          "container@${name}" = {
            after = ["systemd-networkd.service" "nftables.service"];
            # Hashing also discards the system path's Nix string context. The
            # container still restarts for its secrets.
            restartTriggers = lib.mkForce ([(builtins.hashString "sha256" runtimeConfig)] ++ (config.idr.secrets-restart-triggers or {})."container@${name}" or []);
            reloadTriggers = [containerFile.source];
          };
        })
        containers;
    })
  ]);
}
