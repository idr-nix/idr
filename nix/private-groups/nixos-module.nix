{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  range = config.idr.privateIdRange;
  # Keep every owner until after checking for collisions. A group can have
  # many readers, but only the module creating it declares it here.
  claims = lib.groupBy (group: group.name) config.idr.privateGroups;
  collisions = lib.filterAttrs (_: owners: lib.length owners > 1) claims;
  automatic = lib.filterAttrs (name: _: config.users.groups.${name}.gid == null) claims;
  migrating = lib.filterAttrs (_: owners: (lib.head owners).migrateOnBoot) automatic;
  # Groups that are the primary group of a user of their own.
  primary = lib.filter (group: group.user != null) config.idr.privateGroups;
  userOf = group: config.users.users.${group.user};
  # What systemd-sysusers takes as the name of a user or a group.
  accountName = "[a-zA-Z_][a-zA-Z0-9_-]{0,30}";
  assigned = field: accounts: lib.filter (id: id != null) (map (account: account.${field}) (lib.attrValues accounts));
  manifest = pkgs.writeText "private-ids.json" (builtins.toJSON {
    inherit range;
    groups = {
      names = lib.attrNames automatic;
      migrate = lib.attrNames migrating;
      reserved = assigned "gid" config.users.groups;
    };
    users = {
      accounts = map (group: {
        name = group.user;
        group = group.name;
        inherit (config.users.groups.${group.name}) gid;
      }) (lib.filter (group: (userOf group).uid == null) primary);
      reserved = lib.optionals (primary != []) (assigned "uid" config.users.users);
    };
    sysusers = "${config.systemd.package}/bin/systemd-sysusers";
  });
  allocate = "${pkgs.nushell}/bin/nu -n --no-std-lib --no-history ${./allocate-ids.nu} ${manifest}";
  usersScript = !config.systemd.sysusers.enable && !config.services.userborn.enable;
in {
  options.idr = {
    privateGroups = mkOption {
      default = [];
      description = "Groups that the machine creates for individual resources. Declare each group once, at its owner.";
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.nonEmptyStr;
            description = "Name of the group in users.groups.";
          };
          owner = mkOption {
            type = types.nonEmptyStr;
            description = "Resource that owns the group, for reporting name collisions.";
          };
          user = mkOption {
            type = types.nullOr (types.strMatching accountName);
            default = null;
            description = "System user in users.users with this primary group whose UID should also come from the private range.";
          };
          migrateOnBoot = mkOption {
            type = types.bool;
            default = false;
            internal = true;
            description = "This group owns only runtime files and may move out of the system range at boot.";
          };
        };
      });
    };
    privateIdRange = mkOption {
      description = "Inclusive range for new private GIDs and UIDs with the NixOS users activation script.";
      type = types.submodule {
        options = {
          from = mkOption {
            type = types.ints.between 1 65533;
            description = "Lowest ID in the pool.";
          };
          to = mkOption {
            type = types.ints.between 1 65533;
            description = "Highest ID in the pool.";
          };
        };
      };
      default = {
        from = 55000;
        to = 59999;
      };
    };
  };

  config = lib.mkMerge [
    {
      users.groups = lib.mapAttrs (_: _: {}) claims;
      assertions =
        [
          {
            assertion = range.from <= range.to;
            message = "idr.privateIdRange.from must not exceed idr.privateIdRange.to.";
          }
          {
            assertion = lib.all (name: config.users.groups.${name}.name == name) (lib.attrNames claims);
            message = "Use the declared private group names in users.groups without renaming them.";
          }
          {
            assertion = collisions == {};
            message = "These resources would share a private group: ${lib.concatStringsSep "; " (lib.mapAttrsToList (name: owners: "${name} (${lib.concatMapStringsSep ", " (g: g.owner) owners})") collisions)}. Rename one of each.";
          }
          {
            assertion = migrating == {} || (usersScript && (range.to < 400 || range.from > 999));
            message = "Moving private groups at boot needs the NixOS users activation script and a range outside 400–999.";
          }
        ]
        ++ map (group: {
          assertion =
            config.users.users ? ${group.user}
            && (userOf group).enable
            && (userOf group).isSystemUser
            && (userOf group).name == group.user
            && (userOf group).group == group.name
            && builtins.match accountName group.name != null;
          message = "idr.privateGroups: ${group.owner} needs a system user ${group.user} with primary group ${group.name} in users.users.";
        })
        primary;
    }

    (lib.mkIf (usersScript && claims != {}) {
      # Check capacity before stopping any service. Only activation reserves IDs.
      system.preSwitchChecks.idr-private-ids = "PATH=${lib.makeBinPath [pkgs.coreutils pkgs.getent]} ${allocate} --check";
      system.activationScripts.users.text = lib.mkBefore "${allocate} || exit 1";
    })
  ];
}
