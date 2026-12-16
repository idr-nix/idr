# The grpc:// store for a machine's Nix: the plugin built for the Nix it runs,
# connection profiles, build machines that the nix-daemon's build hook uses,
# and the commands that use the profiles.
top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.nix-grpc-store.client;
  packages = import ./packages.nix {
    inherit lib pkgs;
    source = top.inputs.nix-grpc-store;
    nix = config.nix.package;
  };
  profiles = import ./profiles.nix {inherit lib;};
  file = types.either types.path top.idr-lib.types.secret;
  inherit (top.idr-lib) isSecret;
  # A parameter's file as a path on the machine.
  pathOf = value:
    if isSecret value
    then toString value.path
    else "${value}";
  # The runtime secrets of a profile.
  secretsOf = profile: lib.filter isSecret (lib.attrValues profile.parameters);

  # One build machine per system, each with its own `system`, which takes the
  # place of the profile's.
  machines = lib.concatLists (lib.mapAttrsToList (name: machine:
    map (system: {
      hostName = profiles.uriOf cfg.profiles.${machine.profile} {inherit system;};
      protocol = null;
      inherit system;
      inherit (machine) maxJobs speedFactor supportedFeatures mandatoryFeatures;
    })
    machine.systems)
  cfg.buildMachines);
in {
  options.idr.nix-grpc-store.client = {
    enable = lib.mkEnableOption "the grpc:// store for the machine's Nix, and the `nix-grpc-store` command";
    nixPackages = mkOption {
      type = types.listOf types.package;
      default = [config.nix.package];
      defaultText = lib.literalExpression "[config.nix.package]";
      description = ''
        The Nix builds, upstream Nix 2.31 or newer, to build the plugin for.
        The plugin's loader picks the build of the Nix that loads it, and
        leaves grpc:// stores out of any other, with a warning.
      '';
    };
    plugin = mkOption {
      type = types.package;
      readOnly = true;
      description = "The plugin and its loader, in `lib/nix/plugins`.";
    };
    profiles = mkOption {
      default = {};
      description = ''
        Ways to reach a store or farm, by name, for the `nix-grpc-store`
        command and for `buildMachines`. Files of credentials may be runtime
        secrets.
      '';
      type = types.attrsOf (types.submodule (profiles.module {inherit file pathOf;}));
    };
    profilesFile = mkOption {
      type = types.path;
      readOnly = true;
      description = "The profiles as the `nix-grpc-store` command reads them, at `/etc/nix-grpc-store/profiles.json`.";
    };
    buildMachines = mkOption {
      default = {};
      description = ''
        Remote builders for the nix-daemon's build hook, by name, each a
        profile and what it builds. Each system becomes a build machine of
        its own, whose URI has that `system`, in place of the profile's: a
        balancer sends its uploads and queries to a builder of that system.
        With `write`, set the machine's `max-jobs = 0`: the store refuses
        inputs that this machine built, unless a key that it trusts signed
        them or they are content-addressed.
      '';
      type = types.attrsOf (types.submodule {
        options = {
          profile = mkOption {
            type = types.str;
            description = "The profile that reaches the builder or farm.";
          };
          systems = mkOption {
            type = types.nonEmptyListOf types.str;
            example = ["x86_64-linux" "aarch64-linux"];
            description = "The systems that it builds for, as its builders offer them.";
          };
          maxJobs = mkOption {
            type = types.ints.positive;
            default = 1;
            description = "Builds that the hook sends at once, for each system.";
          };
          speedFactor = mkOption {
            type = types.ints.positive;
            default = 1;
            description = "Preference among build machines.";
          };
          supportedFeatures = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["big-parallel" "kvm" "nixos-test"];
            description = "The features that its builders offer, as their `system-features`.";
          };
          mandatoryFeatures = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "Features that a derivation must require to be built there.";
          };
        };
      });
    };
  };

  config = lib.mkMerge [
    {
      idr.nix-grpc-store.client = {
        plugin = packages.pluginsFor cfg.nixPackages;
        profilesFile = pkgs.writeText "nix-grpc-store-profiles.json" (profiles.json cfg.profiles);
      };
    }
    (lib.mkIf cfg.enable {
      assertions =
        [
          {
            assertion = lib.elem config.nix.package cfg.nixPackages;
            message = "idr.nix-grpc-store.client.nixPackages lacks the machine's own Nix, whose nix-daemon and commands load the plugin.";
          }
        ]
        ++ lib.concatLists (lib.mapAttrsToList (name: profile:
          map (message: {
            assertion = false;
            message = "idr.nix-grpc-store.client: ${message}";
          }) (profiles.problems name profile))
        cfg.profiles)
        ++ lib.mapAttrsToList (name: machine: {
          assertion = cfg.profiles ? ${machine.profile} && cfg.profiles.${machine.profile}.login == null;
          message = "idr.nix-grpc-store.client.buildMachines.${name}: profile ${machine.profile} must be one of profiles, with credentials that the nix-daemon reads, not a user's login.";
        })
        cfg.buildMachines;

      # Every Nix of the machine loads the loader, which picks the build of
      # its own Nix. Other plugins stay.
      nix.settings.plugin-files = ["${cfg.plugin}/lib/nix/plugins"];

      idr.secrets-used = lib.concatMap secretsOf (lib.attrValues cfg.profiles);

      nix.buildMachines = machines;
      nix.distributedBuilds = lib.mkIf (machines != []) (lib.mkDefault true);
      environment.etc."nix-grpc-store/profiles.json".source = cfg.profilesFile;
      environment.systemPackages = [
        (pkgs.callPackage ./cli-package.nix {
          inherit (top.self.packages.${pkgs.stdenv.hostPlatform.system}) idr-oidc-login;
          nix = config.nix.package;
        })
      ];
    })
  ];
}
