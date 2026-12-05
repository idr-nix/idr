# What a machine gives its services of `modules.service.nix-daemon`: each
# daemon's user, with a range of subordinate IDs for its builds, and the
# directories of its store. It gives each daemon the machine's Nix and its
# settings, which the daemon's nix.conf includes.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  machine = config;

  daemons = top.idr-lib.concatMapServices (unit: service:
    lib.optional ((service.idr or {}) ? nix-daemon) {
      inherit unit;
      settings = service.idr.nix-daemon;
    })
  config.system.services;
  units = lib.sort lib.lessThan (map (daemon: daemon.unit) daemons);

  # The daemons' builds have ranges of IDs of the size of the machine's own,
  # which its nix-daemon allocates with auto-allocate-uids, in slots after
  # it. The slots end below systemd's foreign UID range at 0x7FFE0000, and so
  # below 2^31, which some programs take for a negative ID.
  idCount = machine.nix.settings.id-count or (128 * 65536);
  base = (machine.nix.settings.start-id or (832 * 1024 * 1024)) + idCount;
  end = 2147352576;
  slots = lib.max 0 ((end - base) / idCount);
  # Each daemon takes the slot that its name hashes to, or the next free one
  # when an earlier name, by their order, has it: a daemon that comes or goes
  # moves no other, unless their names share a slot. A daemon that the
  # running one leaves would keep builds of the old IDs, which another daemon
  # could then use.
  slotOf = let
    hashed = unit: lib.mod (lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" unit))) slots;
    take = taken: unit: let
      free = lib.findFirst (slot: !(taken ? ${toString slot})) 0 (map (step: lib.mod (hashed unit + step) slots) (lib.range 0 (slots - 1)));
    in
      taken // {${toString free} = unit;};
    taken = lib.foldl' take {} units;
  in
    lib.mapAttrs' (slot: unit: lib.nameValuePair unit (lib.toInt slot)) taken;
  fits = slots > 0 && lib.length units <= slots;
  firstId = unit:
    if fits
    then base + idCount * slotOf.${unit}
    else base;

  serviceModule = prefix: {
    name,
    options,
    ...
  }: let
    unit = top.idr-lib.serviceUnitName prefix name;
  in {
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(serviceModule unit)];
      });
    };
    config = lib.optionalAttrs (options ? idr.nix-daemon.machine) {
      idr.nix-daemon.machine = {
        inherit (machine.nix) package settings;
        nixConf = machine.environment.etc."nix/nix.conf".source;
        firstId = firstId unit;
        inherit idCount;
      };
    };
  };
in {
  key = toString ./nixos-module.nix;

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(serviceModule "")];
    });
  };

  config = lib.mkIf (daemons != []) {
    assertions = [
      {
        assertion = lib.allUnique (map (daemon: daemon.settings.user) daemons);
        message = "Services of modules.service.nix-daemon ${lib.concatMapStringsSep ", " (daemon: daemon.unit) daemons} have users of the same name; rename one of the services.";
      }
      {
        assertion = lib.allUnique (map (daemon: daemon.settings.root) daemons);
        message = "Services of modules.service.nix-daemon ${lib.concatMapStringsSep ", " (daemon: daemon.unit) daemons} share a root; give each its own.";
      }
      {
        assertion = fits;
        message = "The machine has ${toString (lib.length units)} services of modules.service.nix-daemon, and IDs for the builds of ${toString slots}, after nix.settings.start-id and id-count of its own nix-daemon and below 2^31.";
      }
    ];

    users.users = lib.listToAttrs (map (daemon: let
      start = firstId daemon.unit;
    in
      lib.nameValuePair daemon.settings.user {
        isSystemUser = true;
        group = daemon.settings.user;
        description = "Nix daemon ${daemon.unit}";
        subUidRanges = [
          {
            startUid = start;
            count = idCount;
          }
        ];
        subGidRanges = [
          {
            startGid = start;
            count = idCount;
          }
        ];
      })
    daemons);
    # The daemon's own group owns its store, which clients may not write:
    # they have a group of their own.
    users.groups = lib.listToAttrs (lib.concatMap (daemon: [
        (lib.nameValuePair daemon.settings.user {})
        (lib.nameValuePair daemon.settings.group {})
      ])
      daemons);

    # Created when missing, and given to the daemon's user also as an
    # existing mountpoint, as of a dataset of its own.
    systemd.tmpfiles.rules =
      lib.concatMap (daemon: let
        inherit (daemon.settings) root user;
      in [
        "d ${root} 0755 ${user} ${user} -"
        "d ${root}/nix 0755 ${user} ${user} -"
        "d ${root}/nix/store 1775 ${user} ${user} -"
        "d ${root}/nix/var 0755 ${user} ${user} -"
      ])
      daemons;
  };
}
