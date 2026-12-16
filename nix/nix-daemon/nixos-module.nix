# What a machine gives its services of `modules.service.nix-daemon`: each
# daemon's user, with a range of subordinate IDs for its builds, and the
# directories of its store. It gives each daemon the machine's Nix and its
# settings, which the daemon's nix.conf includes.
top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  machine = config;

  daemons = top.idr-lib.concatMapServices (unit: service: let
    cfg = service.idr.nix-daemon;
    jobs = toString (cfg.settings.max-jobs or cfg.settings.build-max-jobs or machine.nix.settings.max-jobs);
  in
    lib.optional ((service.idr or {}) ? nix-daemon) {
      inherit unit;
      settings = cfg;
      maxJobs =
        if jobs == "auto"
        then null
        else lib.toIntBase10 jobs;
    })
  config.system.services;

  # Nix locks one 64K block per build on Linux, even without uid-range.
  # The service daemons' ranges start after the host's whole allocation
  # and end below systemd's foreign UID range at 0x7FFE0000.
  idsPerBuild = 65536;
  hostIdCount = machine.nix.settings.id-count or (128 * idsPerBuild);
  base = (machine.nix.settings.start-id or (832 * 1024 * 1024)) + hostIdCount;
  end = 2147352576;
  inherit (machine.idr.nix-daemon) buildSlots;
  idCount = buildSlots * idsPerBuild;
  idSlots = lib.max 0 ((end - base) / idCount);
  automatic = lib.filter (daemon: daemon.maxJobs == null) daemons;
  # Only the target can resolve auto. Ask Nix itself, including on a
  # first boot or after a change to the machine's CPU count.
  checkBuildSlots = pkgs.writers.writeNu "idr-check-nix-build-slots" ''
    let jobs = ^${machine.nix.package}/bin/nix --extra-experimental-features nix-command --max-jobs auto config show max-jobs | str trim | into int
    if $jobs > ${toString buildSlots} {
      error make {msg: $"max-jobs = auto resolves to ($jobs). Set idr.nix-daemon.buildSlots to at least ($jobs) or lower max-jobs."}
    }
  '';
  # Probing for a free slot would move a running daemon when another
  # name sorts before it. Its workers can survive a daemon restart.
  defaultSlot = unit: lib.mod (lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" unit))) (lib.max 1 idSlots);
  byIdSlot = lib.groupBy (daemon: toString daemon.settings.idSlot) daemons;
  freeIdSlot = lib.findFirst (i: !(byIdSlot ? ${toString i})) null (lib.range 0 (lib.min idSlots (lib.length daemons) - 1));

  serviceModule = prefix: {
    config,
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
        defaultSlot = defaultSlot unit;
        firstId = base + idCount * config.idr.nix-daemon.idSlot;
        inherit idCount;
      };
    };
  };
in {
  key = toString ./nixos-module.nix;
  imports = [top.self.modules.nixos.private-groups];

  options.idr.nix-daemon.buildSlots = mkOption {
    type = types.ints.between 1 (end / idsPerBuild);
    default = hostIdCount / idsPerBuild;
    defaultText = lib.literalMD "the host's `nix.settings.id-count` divided by 65,536 (normally 128)";
    description = ''
      Build ID slots per service nix-daemon on this machine. Each reserves
      65,536 subordinate UIDs and GIDs. Provide at least as many slots
      as the largest configured `max-jobs` of these daemons. Changing this
      can move every service daemon's range. The host's own nix-daemon is
      unaffected.
    '';
  };

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(serviceModule "")];
    });
  };

  config = lib.mkIf (daemons != []) {
    assertions =
      [
        {
          assertion = lib.allUnique (map (daemon: daemon.settings.root) daemons);
          message = "Services of modules.service.nix-daemon ${lib.concatMapStringsSep ", " (daemon: daemon.unit) daemons} share a root; give each its own.";
        }
      ]
      ++ map (daemon: {
        assertion = daemon.maxJobs == null || daemon.maxJobs <= buildSlots;
        message = "idr.nix-daemon.buildSlots (${toString buildSlots}) must be at least max-jobs (${toString daemon.maxJobs}) of ${daemon.unit}.";
      })
      daemons
      ++ lib.mapAttrsToList (slot: owners: {
        assertion = lib.length owners == 1 && (lib.head owners).settings.idSlot < idSlots;
        message =
          "Nix daemon build ID slot ${slot} for ${lib.concatMapStringsSep ", " (d: d.unit) owners} must be unique and below ${toString idSlots}."
          + (
            if freeIdSlot == null
            then " There are no free slots after the machine's nix.settings.start-id and id-count."
            else " Set idr.nix-daemon.idSlot = ${toString freeIdSlot} on the new service to keep existing ranges in place."
          );
      })
      byIdSlot;

    system.preSwitchChecks.idr-nix-build-slots = lib.mkIf (automatic != []) "${checkBuildSlots}";
    systemd.services = lib.genAttrs (map (daemon: daemon.unit) automatic) (_: {
      serviceConfig.ExecStartPre = lib.mkBefore ["${checkBuildSlots}"];
    });

    users.users = lib.listToAttrs (map (daemon: let
      start = daemon.settings.machine.firstId;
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
    idr.privateGroups =
      lib.concatMap (daemon: [
        {
          name = daemon.settings.user;
          inherit (daemon.settings) user;
          owner = "store of ${daemon.unit}";
        }
        {
          name = daemon.settings.group;
          owner = "clients of ${daemon.unit}";
        }
      ])
      daemons;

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
