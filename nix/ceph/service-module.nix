# A Ceph cluster's daemons on one machine: monitors, managers, OSDs and
# metadata servers in one mesh workload, and, on the monitors' machines, the
# unit that applies the declared state of the cluster.
#
# No address is known when the configuration is evaluated: every monitor
# keeps its mesh address in the service's shared value `mons`, from which the
# agent of each machine writes ceph.conf's `mon_host`. A deployment restarts
# no daemon itself: the unit `roll` restarts those whose configuration or
# package changed, one at a time in the cluster, each once Ceph says that it
# may stop.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening;
  secretType = top.idr-lib.types.secret;
  common = import ./options.nix {inherit lib;};
  cfg = config.idr.ceph;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  meshId = config.idr.mesh.id;

  # The service manager names the unit after the service's full name.
  directory = dirOf config.configData."node.json".path;
  unit = baseNameOf directory;
  runtime = "idr-ceph-${unit}";
  state = "/var/lib/${runtime}";
  rollState = "idr-ceph-roll-${unit}";
  identity = "${lib.replaceStrings [":"] ["-"] (toString config.idr.mesh.ipv6Prefix)}-${meshId}";
  shared = config.idr.mesh.sharedDirectory;

  programs = pkgs.callPackage ./programs {};
  wrapped = name: tools:
    pkgs.runCommand name {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = name;
    } ''
      makeWrapper ${lib.getExe' programs name} $out/bin/${name} --prefix PATH : ${lib.makeBinPath tools}
    '';
  node = lib.getExe (wrapped "idr-ceph-node" [cfg.package pkgs.iproute2 pkgs.util-linux pkgs.cryptsetup systemdPackage]);
  apply = lib.getExe (wrapped "idr-ceph-apply" [cfg.package pkgs.curl]);

  fsid = cfg.settings.global.fsid or null;
  kinds = ["mon" "mgr" "osd" "mds" "rbd-mirror" "cephfs-mirror"];
  mirrors = ["rbd-mirror" "cephfs-mirror"];
  inherit (cfg.daemons) autoControl autoMds;
  # A unit per selected ID lets a deployment remove just the standbys.
  # Only the instance that owns the ID starts its unit.
  byId = cfg.daemons // {mds = cfg.daemons.mds // lib.genAttrs autoMds (_: {});};
  placedMds = kind: id: kind == "mds" && lib.elem id autoMds;
  # The machine's daemons, as their kind, ID and entity.
  fixed = lib.concatMap (kind:
    lib.mapAttrsToList (id: options: {
      inherit kind id options;
      name = "${kind}.${id}";
      # A mirror is one of the cluster's clients.
      entity =
        if lib.elem kind mirrors
        then "client.${kind}.${id}"
        else "${kind}.${id}";
      unit = "${lib.optionalString (placedMds kind id) "auto-"}${kind}-${id}";
    })
    byId.${kind})
  kinds;
  bootstrap = "client.bootstrap-osd";
  # OSDs sharing a machine must share its failure domain. Keep the
  # numbered OSDs' host if present, and respect explicit placement.
  meshHost =
    cfg.daemons.osd
    == {}
    && !lib.any (
      section:
        lib.any (option: lib.elem (lib.replaceStrings [" " "-"] ["_" "_"] option) ["crush_location" "crush_location_hook"]) (lib.attrNames section)
    ) [(cfg.settings.global or {}) (cfg.settings.osd or {}) (cfg.cluster.config.global or {}) (cfg.cluster.config.osd or {})];
  automatic =
    lib.mapAttrsToList (slot: disk: rec {
      kind = "osd";
      id = "auto-${slot}";
      name = "osd.${id}";
      entity = bootstrap;
      unit = "osd-${id}";
      options = {
        inherit (disk) device;
        inherit meshHost;
        db = null;
        wal = null;
        encryption.key = null;
      };
    })
    cfg.daemons.autoOsd;
  # One pair of units. The mesh assigns their Ceph ID before they start.
  control = lib.optionals autoControl (map (kind: rec {
    inherit kind;
    id = "auto";
    name = "${kind}.${id}";
    entity = name;
    unit = "${kind}-${id}";
    options = {};
  }) ["mon" "mgr"]);
  local = fixed ++ automatic ++ control;
  hasMons = autoControl || cfg.daemons.mon != {};
  # Crash reports of the machine's daemons reach the cluster as this entity.
  crash = local != [] && cfg.cluster.auth ? "client.crash";
  siteOption = what: example: {
    name = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,62}");
      default = null;
      description = "The ${what}'s name.";
    };
    settings = mkOption {
      type = types.attrsOf types.anything;
      default = {};
      inherit example;
      description = ''
        What the ${what} has, in the structure and with the values that
        `radosgw-admin ${what} get` prints. It is set in what the cluster
        has: fields one by one, entries of lists with a `key`, `name` or
        `id` one by one, and new entries are added. What is not named
        here stays as it is.
      '';
    };
  };
  sizeType = types.strMatching "[1-9][0-9]*[MGT]";
  # A bound, or none.
  bound = type: types.nullOr (types.either type (types.enum ["unlimited"]));
  quotaOption = what:
    mkOption {
      type = types.nullOr (types.submodule {
        options = {
          max_size = mkOption {
            type = bound sizeType;
            default = null;
            example = "10G";
            description = "The most data, in mebibytes, gibibytes or tebibytes, or `\"unlimited\"`; left as it is when null.";
          };
          max_objects = mkOption {
            type = bound types.ints.positive;
            default = null;
            description = "The most objects, or `\"unlimited\"`; left as they are when null.";
          };
        };
      });
      default = null;
      description = "A quota for ${what}, as `radosgw-admin quota set`, which then holds; left as it is when null.";
    };
  # A quota as Ceph takes it, where `unlimited` is the bound that means none.
  limitsOf = bytes: unlimited: quota: let
    value = render: v:
      if v == "unlimited"
      then unlimited
      else if v == null
      then null
      else render v;
  in
    lib.filterAttrs (_: v: v != null) {
      max_bytes = value common.bytes quota.${bytes};
      max_objects = value lib.id quota.max_objects;
    };

  # Every entity of the cluster: the declared ones, with Ceph's capabilities
  # for daemons where none are given, and the clients.
  entities =
    lib.mapAttrs (name: entity: {
      inherit (entity) key;
      caps =
        if entity.caps != null
        then entity.caps
        else if lib.hasPrefix "client.rbd-mirror." name
        then {
          mon = "profile rbd-mirror";
          osd = "profile rbd";
        }
        else if lib.hasPrefix "client.cephfs-mirror." name
        then {
          mon = "profile cephfs-mirror";
          mds = "allow r";
          osd = "allow rw tag cephfs metadata=*, allow r tag cephfs data=*";
          mgr = "allow r";
        }
        else if name == bootstrap
        then {
          mon = "profile bootstrap-osd, allow command 'osd dump', allow command 'versions'";
          mgr = "allow command 'osd ok-to-stop'";
        }
        else if name == "client.crash"
        then {
          mon = "profile crash";
          mgr = "profile crash";
        }
        else common.daemonCaps.${common.entityType name} or {};
    })
    cfg.cluster.auth
    // lib.mapAttrs' (_: client: lib.nameValuePair client.entity {inherit (client) key caps;}) cfg.clients
    // lib.optionalAttrs (cfg.keys.admin != null) {
      "client.admin" = {
        key = cfg.keys.admin;
        caps = lib.genAttrs ["mds" "mgr" "mon" "osd"] (_: "allow *");
      };
    };
  entityNames = lib.attrNames entities;

  secretName = name: "key-${lib.replaceStrings ["."] ["-"] name}";
  keyringOf = daemon:
    if daemon.kind == "mon"
    then config.idr.secrets.mon-keyring
    else config.idr.secrets.${secretName daemon.entity};

  managers = lib.genAttrs (lib.filter (id: cfg.cluster.auth ? ${"mgr.${id}"}) cfg.mons) (id: config.idr.secrets.${secretName "mgr.${id}"});
  controlFile = "/run/idr-mesh/shared/${meshId}/control.json";

  # What idr sets in ceph.conf. Daemons keep their data below the service's
  # state directory, and their sockets in runtime directories of their own.
  defaults =
    {
      global = {
        mon_initial_members = cfg.mons;
        ms_bind_ipv4 = false;
        ms_bind_ipv6 = true;
        ms_bind_msgr1 = false;
        run_dir = "/run/${runtime}-$name";
        admin_socket = "$run_dir/asok";
        crash_dir = "${state}/crash";
        log_to_file = false;
        log_to_stderr = true;
        err_to_stderr = true;
        mon_cluster_log_to_file = false;
        mon_cluster_log_to_stderr = false;
        # RocksDB otherwise logs every option at each start.
        debug_rocksdb = "1/5";
      };
      mon.mon_data = "${state}/mon/$id";
      mgr.mgr_data = "${state}/mgr/$id";
      mgr.mgr_module_path = "${pkgs.callPackage ./mgr-modules.nix {ceph = cfg.package;}}";
      osd.osd_data = "${state}/osd/$id";
      mds.mds_data = "${state}/mds/$id";
      # Commands have no socket of their own.
      client.admin_socket = "";
    }
    // lib.listToAttrs (map (daemon:
      lib.nameValuePair daemon.entity ({keyring = (keyringOf daemon).path;}
        # A mirror's socket is in its own directory too, as other daemons'.
        // lib.optionalAttrs (lib.elem daemon.kind mirrors) {
          run_dir = "/run/${runtime}-${daemon.name}";
          admin_socket = "$run_dir/asok";
        }))
    fixed)
    // lib.optionalAttrs autoControl (lib.mapAttrs' (id: key: lib.nameValuePair "mgr.${id}" {keyring = key.path;}) managers);
  settings = lib.recursiveUpdate defaults cfg.settings;

  # A daemon restarts when what it reads at its start changes: its package,
  # its sections of ceph.conf and its own options. Not for the list of
  # monitors, which only a new monitor reads.
  assigned = daemon: autoControl && lib.elem daemon.kind ["mon" "mgr"];
  generation = daemon:
    builtins.hashString "sha256" (builtins.toJSON [
      (toString cfg.package)
      (
        if reaches daemon
        then cfg.peers
        else {}
      )
      (map (section: removeAttrs (settings.${section} or {}) ["mon_initial_members"]) (["global"]
        ++ lib.optional (!(assigned daemon)) daemon.entity
        ++ (
          if lib.elem daemon.kind mirrors
          then ["client"]
          else [daemon.kind]
        )))
      # Not the key that a volume had before: it leaves the configuration
      # once the volume has the new one, which the OSD then runs with.
      (
        if daemon.kind == "osd"
        then daemon.options // {encryption = removeAttrs daemon.options.encryption ["previousKey"];}
        else daemon.options
      )
    ]);

  nodeData = {
    version = 1;
    inherit fsid state;
    static = config.configData."ceph.conf".path;
    conf = "/run/${runtime}/ceph.conf";
    runtime = "/run/${runtime}";
    # The monitors' addresses: as the workload sees the value, and as root
    # reads and proposes it on the host.
    mons = {
      declared = cfg.mons;
      local = lib.attrNames cfg.daemons.mon;
      value = "/run/idr-mesh/shared/${meshId}/mons.json";
      stored = "${shared}/values/${meshId}/mons.json";
      proposal = "${shared}/proposals/mons.json";
      keyring =
        if hasMons
        then config.idr.secrets.mon-keyring.path
        else null;
    };
    control =
      if autoControl
      then {
        value = controlFile;
        stored = "${shared}/values/${meshId}/control.json";
        proposal = "${shared}/proposals/control.json";
        instance = "${shared}/host/instance.json";
        managers = lib.mapAttrs (_: key: key.path) managers;
        inherit autoMds;
      }
      else null;
    roll = {
      stored = "${shared}/values/${meshId}/roll.json";
      proposal = "${shared}/proposals/roll.json";
      turn = {
        workload = unit;
        journal = "/var/lib/${rollState}/${identity}.json";
      };
    };
    keys = {
      value = "/run/idr-mesh/shared/${meshId}/monkey.json";
      stored = "${shared}/values/${meshId}/monkey.json";
      proposal = "${shared}/proposals/monkey.json";
    };
    stage = "/run/${runtime}-stage";
    drafts = "/var/lib/idr-mesh/drafts";
    addresses = true;
    units = lib.optional hasMons "${unit}-apply" ++ lib.optional crash "${unit}-crash";
    daemons = map (daemon:
      {
        inherit (daemon) kind id;
        unit = "${unit}-${daemon.unit}";
        generation = generation daemon;
        keyring =
          if autoControl && daemon.kind == "mgr"
          then ""
          else (keyringOf daemon).path;
      }
      // lib.optionalAttrs (assigned daemon) {
        sections =
          lib.mapAttrs (_: section: builtins.hashString "sha256" (builtins.toJSON section))
          (lib.filterAttrs (name: _: lib.hasPrefix "${daemon.kind}." name) cfg.settings);
      }
      // lib.optionalAttrs (daemon.entity == bootstrap) {
        allocate = {
          inherit (daemon.options) device meshHost;
          reserved = lib.attrNames cfg.cluster.osds;
        };
      }
      // lib.optionalAttrs (daemon.kind == "osd" && daemon.entity != bootstrap) {
        inherit (daemon.options) device db wal;
        inherit (cfg.cluster.osds.${daemon.id}) uuid;
        encryption =
          if daemon.options.encryption.key != null
          then {
            name = "${runtime}-osd-${daemon.id}";
            key = config.idr.secrets."luks-osd-${daemon.id}".path;
            previous =
              if daemon.options.encryption.previousKey != null
              then config.idr.secrets."luks-osd-${daemon.id}-previous".path
              else null;
          }
          else null;
      })
    local;
  };

  clusterData =
    declaredData
    // {
      version = 1;
      conf = "/run/${runtime}/ceph.conf";
      # The unit acts as the monitors' own entity, with the key that the
      # machine's monitor runs with: its store has it, also while the
      # monitors wait with a new key for all their machines to have it.
      keyring = let
        mine = lib.filter (name: lib.elem name cfg.mons) (lib.attrNames cfg.daemons.mon);
      in
        if mine == []
        then config.idr.secrets.mon-keyring.path
        else "${state}/mon/${lib.head mine}/keyring";
      control =
        if autoControl
        then {
          value = controlFile;
          stores = "${state}/mon";
        }
        else null;
      admin = config.idr.secrets.admin-keyring.path;
      auth = config.idr.secrets.auth.path;
      lease = "/run/idr-mesh/leases/apply.json";
      status = "/run/${runtime}-apply/status.json";
      inherit (config.idr.mesh.declarations.cluster) check;
    };
  # The declared manager modules, and those that what is declared needs:
  # the managers keep snapshot schedules in a module of their own.
  board = cfg.cluster.mgr.dashboard;
  # The keys that the unit `apply` applies.
  applied = [config.idr.secrets.mon-keyring config.idr.secrets.admin-keyring config.idr.secrets.auth] ++ lib.optionals (board.ssl.cert != null) [config.idr.secrets.dashboard-cert config.idr.secrets.dashboard-key];
  modules = lib.unique (cfg.cluster.mgr.modules
    ++ lib.optional (lib.any (fs: fs.snap_schedules != {}) (lib.attrValues cfg.cluster.fs)) "snap_schedule"
    ++ lib.optional (board.users != {} || board.ssl.cert != null) "dashboard"
    ++ lib.optional (lib.any (fs: fs.mirroring != null) (lib.attrValues cfg.cluster.fs)) "mirroring");
  boardUsers = lib.imap0 (index: name: {
    inherit name;
    variable = "D${toString index}";
  }) (lib.attrNames board.users);
  accountId = name:
    if name == null
    then null
    else cfg.cluster.rgw.accounts.${name}.id;
  declaredData = {
    inherit fsid;
    mons = cfg.mons;
    osds = lib.mapAttrs (_: osd: {inherit (osd) uuid out device_class;}) cfg.cluster.osds;
    crush_rules = lib.mapAttrs (_: rule: lib.filterAttrs (_: v: v != null) {inherit (rule) root failure_domain device_class erasure_code_profile steps;} // lib.optionalAttrs (rule.steps != null) {inherit (rule) type;}) cfg.cluster.crush.rules;
    erasure_code_profiles = lib.mapAttrs (_: lib.mapAttrs (_: common.render)) cfg.cluster.erasure_code_profiles;
    config = lib.mapAttrs (_: options: lib.mapAttrs (_: common.render) (lib.filterAttrs (_: v: v != null) options)) cfg.cluster.config;
    # The managers keep snapshot schedules in a module of their own.
    modules = modules;
    pools =
      lib.mapAttrs (_: pool: {
        inherit (pool) type erasure_code_profile application;
        quota = limitsOf "max_bytes" 0 pool.quota;
        properties = lib.mapAttrs (_: common.render) (lib.filterAttrs (_: v: v != null) pool.properties);
      })
      cfg.cluster.pools;
    existing_pool_properties = lib.mapAttrs (_: properties: lib.mapAttrs (_: common.render) (lib.filterAttrs (_: v: v != null) properties)) cfg.cluster.existing_pool_properties;
    fs =
      lib.mapAttrs (_: fs: {
        inherit (fs) metadata_pool data_pools;
        subvolume_groups = lib.attrNames fs.subvolume_groups;
        mirroring =
          if fs.mirroring == null
          then null
          else lib.mapAttrs (_: peer: {inherit (peer) client fs;}) fs.mirroring.peers;
        subvolumes = subvolumesOf null fs.subvolumes ++ lib.concatLists (lib.mapAttrsToList (group: inner: subvolumesOf group inner.subvolumes) fs.subvolume_groups);
        properties = lib.mapAttrs (_: common.render) (lib.filterAttrs (_: v: v != null) fs.properties);
      })
      cfg.cluster.fs;
    rbd =
      lib.mapAttrs (here: pool: {
        namespaces = lib.attrNames pool.namespaces;
        images =
          imagesOf here null pool.images
          ++ lib.concatLists (lib.mapAttrsToList (namespace: inner: imagesOf here namespace inner.images) pool.namespaces);
        mirroring =
          if pool.mirroring == null
          then null
          else {
            inherit (pool.mirroring) mode;
            peers = lib.mapAttrs (_: peer: {inherit (peer) client direction;}) pool.mirroring.peers;
          };
      })
      cfg.cluster.rbd;
    rgw_users = lib.mapAttrs (_: user:
      {
        inherit (user) display_name email max_buckets account_root system;
        account =
          if user.account == null
          then null
          else cfg.cluster.rgw.accounts.${user.account}.id;
      }
      // lib.optionalAttrs (user.user_quota != null) {user_quota = limitsOf "max_size" (-1) user.user_quota;}
      // lib.optionalAttrs (user.bucket_quota != null) {bucket_quota = limitsOf "max_size" (-1) user.bucket_quota;})
    cfg.cluster.rgw.users;
    rgw_buckets = lib.mapAttrs (_: bucket: {inherit (bucket) owner versioning policy;}) cfg.cluster.rgw.buckets;
    rgw_endpoint = cfg.cluster.rgw.endpoint;
    rgw_accounts = lib.mapAttrs' (name: account:
      lib.nameValuePair account.id {
        inherit name;
        inherit (account) email limits;
      })
    cfg.cluster.rgw.accounts;
    rgw_roles =
      lib.mapAttrsToList (_: role: {
        inherit (role) name path assume_role_policy max_session_duration policies;
        account = accountId role.account;
      })
      cfg.cluster.rgw.roles;
    # The lists that the cluster's services keep, each with its entries.
    rosters =
      lib.concatLists (lib.mapAttrsToList (pool: declared:
        lib.optional (declared.mirroring != null && declared.mirroring.snapshot_schedules != []) {
          kind = "mirror_schedules";
          spec = "${pool}/";
          entries = map (schedule: schedule.interval + lib.optionalString (schedule.start_time != null) " ${schedule.start_time}") declared.mirroring.snapshot_schedules;
        })
      cfg.cluster.rbd)
      ++ lib.concatLists (lib.mapAttrsToList (fs: declared:
        lib.optional (declared.mirroring != null) {
          kind = "mirror_directories";
          inherit fs;
          entries = declared.mirroring.directories;
        })
      cfg.cluster.fs)
      ++ lib.mapAttrsToList (uid: user: {
        kind = "user_policies";
        inherit uid;
        entries = user.managed_policies;
      }) (lib.filterAttrs (_: user: user.managed_policies != []) cfg.cluster.rgw.users)
      ++ lib.concatLists (lib.mapAttrsToList (fs: declared:
        lib.concatLists (lib.mapAttrsToList (path: directory:
          [
            {
              kind = "snap_schedules";
              inherit fs path;
              entries = map (schedule: schedule.repeat + lib.optionalString (schedule.start != null) " ${schedule.start}") directory.schedules;
            }
          ]
          ++ lib.optional (directory.retention != {}) {
            kind = "snap_retention";
            inherit fs path;
            # In the order in which the manager tells it.
            entries = [(lib.concatMapStrings (unit: lib.optionalString (directory.retention ? ${unit}) "${toString directory.retention.${unit}}${unit}") ["n" "m" "h" "d" "w" "M" "y"])];
          })
        declared.snap_schedules))
      cfg.cluster.fs)
      ++ lib.concatLists (lib.mapAttrsToList (pool: declared: let
        purge = spec: schedules:
          lib.optional (schedules != []) {
            kind = "trash_purge";
            inherit spec;
            entries = map (schedule: schedule.interval + lib.optionalString (schedule.start_time != null) " ${schedule.start_time}") schedules;
          };
      in
        purge "${pool}/" declared.trash_purge_schedules
        ++ lib.concatLists (lib.mapAttrsToList (namespace: inner: purge "${pool}/${namespace}/" inner.trash_purge_schedules) declared.namespaces))
      cfg.cluster.rbd);
    dashboard =
      if lib.elem "dashboard" modules
      then {
        users = lib.mapAttrs (_: user: {inherit (user) roles enabled name email;}) board.users;
        cert =
          if board.ssl.cert != null
          then config.idr.secrets.dashboard-cert.path
          else null;
        key =
          if board.ssl.cert != null
          then config.idr.secrets.dashboard-key.path
          else null;
      }
      else null;
    rgw_site =
      if cfg.cluster.rgw.realm == null
      then null
      else {
        inherit (cfg.cluster.rgw) realm;
        zonegroup = {inherit (cfg.cluster.rgw.zonegroup) name settings;};
        zone = {
          inherit (cfg.cluster.rgw.zone) name settings endpoints;
          system_access =
            if cfg.cluster.rgw.zone.system_key == null
            then null
            else cfg.cluster.rgw.zone.system_key.access_key;
        };
        inherit (cfg.cluster.rgw) master;
      };
    # What the secrets must have, so that secrets of another declaration
    # are not applied.
    entities = entityNames;
    access_keys = lib.mapAttrs (_: user: lib.attrNames user.keys) cfg.cluster.rgw.users;
  };
  subvolumesOf = group:
    lib.mapAttrsToList (name: subvolume: {
      inherit group name;
      inherit (subvolume) namespace_isolated;
      # 0 for none, which Ceph calls infinite.
      size =
        if subvolume.size == null
        then null
        else if subvolume.size == "unlimited"
        then 0
        else common.bytes subvolume.size;
    });
  imagesOf = pool: namespace:
    lib.mapAttrsToList (name: image: {
      inherit namespace name;
      inherit (image) features mirroring;
      size = common.bytes image.size;
      snapshots =
        lib.mapAttrsToList (snapshot: declared: {
          name = snapshot;
          inherit (declared) protected;
        })
        image.snapshots;
      parent =
        if image.parent == null
        then null
        else {
          pool =
            if image.parent.pool == null
            then pool
            else image.parent.pool;
          inherit (image.parent) namespace image snapshot;
        };
    });

  # The declared entities with their keys, for the unit that applies them.
  # The gateway users' keys, each with the variable of its secret.
  gatewayKeys = lib.imap0 (index: entry: entry // {variable = "R${toString index}";}) (lib.concatLists (lib.mapAttrsToList (uid: user:
    lib.mapAttrsToList (access: secret: {inherit uid access secret;}) user.keys)
  cfg.cluster.rgw.users));
  authTemplate = builtins.toJSON {
    entities = lib.listToAttrs (lib.imap0 (index: name:
      lib.nameValuePair name {
        key = "$K${toString index}";
        inherit (entities.${name}) caps;
      })
    entityNames);
    rgw = lib.mapAttrs (uid: _: lib.listToAttrs (map (entry: lib.nameValuePair entry.access ("$" + entry.variable)) (lib.filter (entry: entry.uid == uid) gatewayKeys))) cfg.cluster.rgw.users;
    dashboard = lib.listToAttrs (map (entry: lib.nameValuePair entry.name ("$" + entry.variable)) boardUsers);
    # The zone's system key, as the declaration has it: with a realm alone.
    rgw_system =
      if cfg.cluster.rgw.realm == null || cfg.cluster.rgw.zone.system_key == null
      then null
      else "$S0";
  };

  # Where daemons keep their data, which idr decides and checks.
  reserved = ["mon_data" "mgr_data" "osd_data" "mds_data" "bluestore_block_path" "bluestore_block_db_path" "bluestore_block_wal_path" "osd_objectstore" "keyring"];
  sealed = daemon: daemon.kind == "osd" && daemon.options.encryption.key != null;
  # Managers and mirrors reach the other clusters: managers check a CephFS
  # mirror's peer, and mirrors replicate. A mirror also connects to its own
  # cluster anew, as Ceph finds a cluster's ceph.conf by its name.
  reaches = daemon: lib.elem daemon.kind mirrors || (cfg.peers != {} && daemon.kind == "mgr");
  # Each other cluster's ceph.conf, which a unit of the workload keeps
  # current with the cluster's monitors' addresses, as a client's.
  peerRuntime = site: "${runtime}-peer-${site}";
  peerData = site: peer: {
    version = 1;
    inherit (peer) fsid;
    state = "/var/empty";
    static = config.configData."peer-${site}.conf".path;
    conf = "/run/${peerRuntime site}/ceph.conf";
    runtime = "/run/${peerRuntime site}";
    mons = {
      declared = peer.mons;
      local = [];
      value = "/run/idr-mesh/shared/${peer.meshId}/mons.json";
      stored = "";
      proposal = "";
    };
    roll = {
      stored = "";
      proposal = "";
    };
    stage = "";
    addresses = false;
    daemons = [];
    units = [];
  };
  peerConf = site: peer:
    common.toConf {
      global = {
        inherit (peer) fsid;
        ms_bind_ipv4 = false;
        ms_bind_ipv6 = true;
        log_to_file = false;
        log_to_stderr = true;
        err_to_stderr = true;
        admin_socket = "";
      };
      ${peer.entity}.keyring = config.idr.secrets."peer-${site}".path;
    };
  # The ports of the monitors, by messenger v2 alone, and of the other
  # daemons, as any section of ceph.conf or of the central configuration
  # sets their range; and those of the managers' modules that serve HTTP.
  setPorts = name:
    lib.concatMap (section: lib.optional ((section.${name} or null) != null) (lib.toInt (toString section.${name})))
    (lib.attrValues settings ++ lib.attrValues cfg.cluster.config);
  lowest = lib.foldl' lib.min 6800 (setPorts "ms_bind_port_min");
  highest = lib.foldl' lib.max 7568 (setPorts "ms_bind_port_max");
  daemonPorts = [
    {
      proto = "tcp";
      port = 3300;
    }
    {
      proto = "tcp";
      port = {
        from = lowest;
        to = highest;
      };
    }
  ];
  managerPort = option: default: let
    set = cfg.cluster.config.mgr.${option} or null;
  in
    if set == null
    then default
    else lib.toInt (toString set);
  managerPorts = map (port: {
    proto = "tcp";
    inherit port;
  }) (lib.optionals (lib.elem "dashboard" modules) [(managerPort "mgr/dashboard/server_port" 8080) (managerPort "mgr/dashboard/ssl_server_port" 8443)] ++ lib.optional (lib.elem "prometheus" modules) (managerPort "mgr/prometheus/server_port" 9283));
  # Where a client in the workload's namespace reaches the metrics of the
  # machine's managers: the address that their prometheus module listens
  # on, or loopback for a wildcard, as by default. A host name is resolved
  # only on the machine. A standby manager answers with no metrics.
  managerMetrics = let
    set = cfg.cluster.config.mgr."mgr/prometheus/server_addr" or null;
    host =
      if set == null
      then "::"
      else toString set;
    address = top.idr-lib.listenerAddress host;
  in
    if (autoControl || cfg.daemons.mgr != {}) && lib.elem "prometheus" modules && address != null
    then {
      inherit address;
      port = managerPort "mgr/prometheus/server_port" 9283;
    }
    else null;
  managerAlerts = let
    own = ''source=${builtins.toJSON unit},endpoint="mgr"'';
  in {
    IdrCephMetricsMissing = {
      expr = ''absent_over_time(ceph_health_status{${own}}[10m])'';
      annotations.summary = "No Ceph manager for ${unit} has reported cluster health for ten minutes.";
    };
    IdrCephHealthWarning = {
      expr = ''max by (source) (ceph_health_status{${own}}) == 1'';
      for = "15m";
      annotations.summary = "Ceph ${unit} reports HEALTH_WARN.";
    };
    IdrCephHealthError = {
      expr = ''max by (source) (ceph_health_status{${own}}) == 2'';
      for = "2m";
      labels.severity = "page";
      annotations.summary = "Ceph ${unit} reports HEALTH_ERR. Check the monitors, placement groups and OSDs.";
    };
    IdrCephOsdDown = {
      expr = ''max by (source, ceph_daemon) (ceph_osd_up{${own}}) == 0'';
      for = "5m";
      labels.severity = "page";
      annotations.summary = "Ceph {{ $labels.ceph_daemon }} is down in ${unit}.";
    };
    IdrCephSpaceLow = {
      expr = ''max by (source) (ceph_cluster_total_used_raw_bytes{${own}} / (ceph_cluster_total_bytes{${own}} > 0)) > 0.75'';
      for = "15m";
      annotations.summary = "Ceph ${unit} is using {{ $value | humanizePercentage }} of raw capacity.";
    };
  };
  daemonUnit = daemon: let
    keyrings =
      if autoControl && daemon.kind == "mgr"
      then lib.attrValues managers
      else [(keyringOf daemon)];
    targets = map (key: key.restartTarget) keyrings ++ lib.optional (sealed daemon) config.idr.secrets."luks-osd-${daemon.id}".restartTarget;
    exe =
      {
        mon = "ceph-mon";
        mgr = "ceph-mgr";
        osd = "ceph-osd";
        mds = "ceph-mds";
        rbd-mirror = "rbd-mirror";
        cephfs-mirror = "cephfs-mirror";
      }
      .${
        daemon.kind
      };
  in {
    description = "Ceph ${daemon.name} of ${unit}";
    environment = lib.optionalAttrs (reaches daemon) {CEPH_CONF = "/run/${runtime}-${daemon.name}/$cluster.conf";};
    # The unit `roll` restarts it, once the cluster can do without it.
    restartIfChanged = false;
    after = ["${unit}.service" "time-sync.target"] ++ targets;
    wants = ["time-sync.target"] ++ targets;
    serviceConfig =
      {
        ExecStart = "${node} daemon ${directory}/node.json ${daemon.kind} ${daemon.id} ${generation daemon} ${lib.getExe' cfg.package exe}";
        User = runtime;
        StateDirectory = runtime;
        StateDirectoryMode = "0750";
        RuntimeDirectory = "${runtime}-${daemon.name}";
        SyslogIdentifier = "${unit}-${daemon.unit}";
        SupplementaryGroups = map (key: key.group) keyrings ++ lib.optional (daemon.kind == "osd") "disk" ++ lib.optionals (reaches daemon) (map (site: config.idr.secrets."peer-${site}".group) (lib.attrNames cfg.peers));
        LimitNOFILE = 1048576;
        LimitNPROC = 1048576;
        UMask = "0022";
        SystemCallFilter = ["@system-service"];
        TasksMax = "infinity";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        Restart = "always";
        RestartSec = 5;
        # An OSD flushes what it has on a stop.
        TimeoutStopSec = 120;
      }
      // lib.optionalAttrs (placedMds daemon.kind daemon.id) {
        ExecCondition = "${node} selected ${directory}/node.json ${daemon.kind} ${daemon.id}";
      }
      // lib.optionalAttrs (daemon.kind == "osd") {
        # BlueStore asks for the device's properties.
        PrivateDevices = false;
        ProtectKernelTunables = false;
        # Of the machine's devices, the OSD reaches its own alone. A sealed
        # OSD's volume is a device of the device mapper, which root makes
        # when the unit starts.
        DeviceAllow =
          map (path: "${path} rw") (lib.filter (path: path != null) [daemon.options.device daemon.options.db daemon.options.wal])
          ++ lib.optionals (sealed daemon) ["/dev/mapper/control rw" "block-device-mapper rw"];
      }
      // lib.optionalAttrs (reaches daemon) {
        # Its own cluster and each other cluster in a ceph.conf named after
        # it, where Ceph looks for a cluster's when the daemon connects to it.
        ExecStartPre =
          ["${lib.getExe' pkgs.coreutils "ln"} -sfn /run/${runtime}/ceph.conf /run/${runtime}-${daemon.name}/ceph.conf"]
          ++ map (site: "${lib.getExe' pkgs.coreutils "ln"} -sfn /run/${peerRuntime site}/ceph.conf /run/${runtime}-${daemon.name}/${site}.conf") (lib.attrNames cfg.peers);
      }
      // lib.optionalAttrs (sealed daemon) {
        # Root opens the OSD's encrypted volume. cryptsetup then waits on a
        # semaphore for the host's udev, which has to see it.
        ExecStartPre = ["+${node} unlock ${directory}/node.json ${daemon.id}"];
        PrivateIPC = false;
        # A stopped OSD leaves its device: free for a disk that is retired.
        ExecStopPost = ["+-${lib.getExe pkgs.cryptsetup} close ${runtime}-osd-${daemon.id}"];
      };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Ceph on ${unit} must unlock each OSD with its previous key before changing the LUKS key."
      (lib.concatMap (osd: [osd.encryption.key osd.encryption.previousKey]) (lib.attrValues cfg.daemons.osd)))
    top.self.modules.service.preset
    top.self.modules.service.mesh
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${runtime}";};})
  ];

  options.idr.ceph = {
    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix {};
      defaultText = lib.literalMD "nixpkgs' Ceph with the patches that `nix/ceph/package.nix` in IDR explains, the flake's package `ceph`";
      description = "The Ceph package.";
    };

    secretSettings = mkOption {
      type = common.secretSections top.idr-lib.types.secretSource;
      default = {};
      example = lib.literalExpression ''
        {
          "client.rgw.a" = {
            rgw_keystone_barbican_password.secret = {sopsFile = ./rgw.enc.json; key = "barbican";};
            rgw_keystone_admin_password_path.secretFile = {sopsFile = ./rgw.enc.json; key = "keystone";};
          };
        }
      '';
      description = ''
        Options of the clients' ceph.conf whose values are secrets, by
        section and option, in the section `client` or a client's `entity`
        section, as `client.rgw.a`. The daemons of the cluster take none:
        a manager module's password has no place here, and `cluster.config`
        would put it into the Nix store. Ceph does not tell whether an option takes a file or a
        value, so `secretFile` gives the path of the secret's file and
        `secret` the value itself, each with the secret's source. The
        machine of each client whose sections hold an option provides its
        secret, and a ceph.conf with values in it is for the readers of the
        client's key alone.
      '';
    };

    settings = mkOption {
      type = common.sections;
      default = {};
      example = lib.literalExpression ''
        {
          global.fsid = "6f1c2a34-9d0e-4b7a-8c15-2e9f0a1b3c4d";
          osd.osd_memory_target = 4294967296;
          "osd.3".osd_max_backfills = 1;
        }
      '';
      description = ''
        ceph.conf, by its sections and options. `global.fsid` is required. A
        daemon reads it when it starts: a change restarts the daemons that it
        concerns, one at a time in the cluster. A section `osd.<n>` of an
        OSD that the cluster numbers itself applies at that OSD's next
        restart. Options that daemons take at
        runtime belong in `cluster.config`. idr sets the monitors' addresses,
        the daemons' addresses, directories and keyrings.
      '';
    };

    mons = mkOption {
      type = types.listOf (types.strMatching common.daemonId);
      example = ["a" "b" "c"];
      description = "The IDs of the cluster's monitors, on all of its machines. Use `daemons.autoControl` to assign them or place each with `daemons.mon`. A monitor that leaves this list leaves the cluster.";
    };

    psk = mkOption {
      type = secretType;
      description = "WireGuard preshared key between the cluster's machines, as a runtime secret reference or a secret source.";
    };

    keys = {
      mon = mkOption {
        type = types.nullOr secretType;
        default = null;
        description = "The monitors' key (`mon.`). The machines with monitors read it.";
      };
      admin = mkOption {
        type = types.nullOr secretType;
        default = null;
        description = "The administrator's key (`client.admin`). The machines with monitors read it.";
      };
    };

    peers = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "The mesh ID of the other cluster's service.";
          };
          fsid = mkOption {
            type = types.str;
            description = "The other cluster's `fsid`.";
          };
          mons = mkOption {
            type = types.nonEmptyListOf types.str;
            description = "The other cluster's `mons`.";
          };
          psk = mkOption {
            type = top.idr-lib.types.sharedSecret;
            description = "The preshared key with the other cluster's service on the mesh: the `psk` of the client that it declares for this cluster.";
          };
          entity = mkOption {
            type = types.strMatching "client\\.[A-Za-z0-9_-]+";
            example = "client.mirror-remote";
            description = "The entity of the other cluster as which this cluster reaches it: one of its `clients`, with this cluster's mesh ID as its `meshId`.";
          };
          key = mkOption {
            type = top.idr-lib.types.sharedSecret;
            description = "The entity's key.";
          };
        };
      });
      default = {};
      description = ''
        Other clusters, by their site names, which this cluster's managers and
        mirrors reach: an RBD mirror replicates images from such a cluster, a
        CephFS mirror replicates snapshots to it, and a manager checks a
        filesystem's mirroring peer.
      '';
    };

    daemons = {
      autoControl = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Claim one ID from `mons` for a monitor and a manager on this
          mesh instance. Set this on all control machines and declare
          `cluster.auth."mgr.<id>".key` for each ID.
        '';
      };
      autoMds = mkOption {
        type = types.listOf (types.strMatching common.daemonId);
        default = [];
        example = ["a" "b" "c"];
        description = ''
          IDs from `mons` on which to run a CephFS metadata server alongside
          the monitor and manager. Give all `autoControl` instances the same
          list and declare `cluster.auth."mds.<id>".key` for each listed ID.
        '';
      };
      mon = mkOption {
        type = types.attrsOf (types.submodule {});
        default = {};
        example = {a = {};};
        description = "Monitors on this machine, by their IDs in `mons`. One that is no longer in `mons` leaves the cluster and stays down.";
      };
      mgr = mkOption {
        type = types.attrsOf (types.submodule {});
        default = {};
        example = {a = {};};
        description = "Managers on this machine, by their IDs. Each needs `cluster.auth.\"mgr.<id>\"`.";
      };
      mds = mkOption {
        type = types.attrsOf (types.submodule {});
        default = {};
        example = {a = {};};
        description = "Metadata servers on this machine, by their IDs. Each needs `cluster.auth.\"mds.<id>\"`.";
      };
      rbd-mirror = mkOption {
        type = types.attrsOf (types.submodule {});
        default = {};
        example = {a = {};};
        description = "RBD mirrors on this machine, by their IDs: each replicates images from the `peers` that the cluster's pools name. Each needs `cluster.auth.\"client.rbd-mirror.<id>\"`.";
      };
      cephfs-mirror = mkOption {
        type = types.attrsOf (types.submodule {});
        default = {};
        example = {a = {};};
        description = "CephFS mirrors on this machine, by their IDs: each replicates the snapshots of mirrored directories to the `peers` that the filesystems name. Each needs `cluster.auth.\"client.cephfs-mirror.<id>\"`.";
      };
      autoOsd = mkOption {
        type = types.attrsOf (types.submodule {
          options.device = mkOption {
            type = types.externalPath;
            description = "Blank block device for the first start, then the same device on every boot.";
          };
        });
        default = {};
        example = {data.device = "/dev/vdb";};
        description = ''
          Dedicated devices by stable local slot name. Ceph assigns each
          OSD a number on first start with the key of `client.bootstrap-osd`.
          The same slots can be used on every machine.
        '';
      };
      osd = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            device = mkOption {
              type = types.path;
              example = "/dev/disk/by-id/nvme-example";
              description = "The OSD's block device. A new OSD is made on it only when it is blank; a device that holds anything but this OSD is refused.";
            };
            db = mkOption {
              type = types.nullOr types.path;
              default = null;
              description = "A device for the OSD's RocksDB, when not on `device`. A blank one that is declared for an OSD that exists is attached to it at the OSD's next start.";
            };
            wal = mkOption {
              type = types.nullOr types.path;
              default = null;
              description = "A device for the OSD's write-ahead log, when not with its RocksDB. A blank one that is declared for an OSD that exists is attached to it at the OSD's next start.";
            };
            encryption.key = mkOption {
              type = types.nullOr secretType;
              default = null;
              description = "The key of a LUKS volume on `device` that holds the OSD: its data is then encrypted at rest. The volume is made on a blank device.";
            };
            encryption.previousKey = mkOption {
              type = types.nullOr secretType;
              default = null;
              description = "The key that the volume had before `encryption.key`. While it is set, a volume that `encryption.key` does not open gets that key in place of this one, when the OSD restarts.";
            };
          };
        });
        default = {};
        example = lib.literalExpression ''{"0".device = "/dev/disk/by-id/nvme-example";}'';
        description = "OSDs on this machine, by their numbers. Each needs `cluster.auth.\"osd.<number>\"`.";
      };
    };

    cluster = {
      auth = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            key = mkOption {
              type = secretType;
              description = "The entity's cephx key. The machines with monitors read it, and the machine of the daemon.";
            };
            caps = mkOption {
              type = types.nullOr (types.attrsOf types.str);
              default = null;
              example = {
                mon = "profile rbd";
                osd = "profile rbd pool=rbd";
              };
              description = "The entity's capabilities; Ceph's own for a daemon when null.";
            };
          };
        });
        default = {};
        description = ''
          The cluster's cephx entities other than `mon.`, `client.admin` and
          the `clients`: one for each manager, OSD and metadata server, as
          `osd.0`. Ceph owns the keys of automatically allocated OSDs.
          Any other entity that leaves the configuration is removed from
          the cluster, with its access.
        '';
      };

      osds = mkOption {
        type = types.attrsOf (types.submodule ({name, ...}: {
          options.out = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the OSD is out, as `ceph osd out`: the cluster then moves its data to others, before the OSD is removed. An OSD that is not declared out is marked in when it is up.";
          };
          options.device_class = mkOption {
            type = types.nullOr (types.strMatching "[A-Za-z0-9_-]+");
            default = null;
            example = "ssd";
            description = "The OSD's class in the CRUSH tree, as `ceph osd crush set-device-class`; the one that Ceph finds for its device when null.";
          };
          options.uuid = mkOption {
            type = types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
            default = common.osdUuid (toString fsid) name;
            defaultText = lib.literalMD "derived from the cluster's `fsid` and the OSD's number";
            description = "The OSD's UUID.";
          };
        }));
        description = "The cluster's OSDs by their numbers; by default, those of `auth`.";
      };

      crush.rules = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            root = mkOption {
              type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
              default = "default";
              description = "The bucket of the CRUSH tree where the rule starts.";
            };
            failure_domain = mkOption {
              type = types.strMatching "[a-z0-9-]+";
              default = "host";
              example = "rack";
              description = "The kind of bucket that holds one replica at most.";
            };
            device_class = mkOption {
              type = types.nullOr (types.strMatching "[A-Za-z0-9_-]+");
              default = null;
              example = "ssd";
              description = "The class of the devices that the rule takes; any when null.";
            };
            erasure_code_profile = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "ec21";
              description = "The erasure code profile, of `erasure_code_profiles`, whose rule this is, as `ceph osd crush rule create-erasure <name> <profile>`, in place of `root`, `failure_domain` and `device_class`.";
            };
            steps = mkOption {
              type = types.nullOr (types.nonEmptyListOf (types.strMatching "(take|choose|chooseleaf|emit|set_[a-z_]+)( [A-Za-z0-9._~:-]+)*"));
              default = null;
              example = ["take default class ssd" "chooseleaf firstn 1 type host" "emit" "take default class hdd" "chooseleaf firstn -1 type host" "emit"];
              description = "The rule's steps in the language of the CRUSH map, each without its `step`, in place of `root`, `failure_domain` and `device_class`: for what the other forms cannot say, as replicas on devices of two classes. The cluster's `crushtool` checks them before they are installed.";
            };
            type = mkOption {
              type = types.enum ["replicated" "erasure"];
              default = "replicated";
              description = "The type of the pools that a rule of `steps` is for.";
            };
          };
        });
        default = {};
        example = lib.literalExpression ''{fast = {device_class = "ssd";};}'';
        description = ''
          CRUSH rules. A replicated one, as `ceph osd crush rule create-replicated
          <name> <root> <failure_domain> [<device_class>]`, the rule of an
          erasure code profile, or one of its own `steps`. A pool takes one
          with its property `crush_rule`. A rule that exists is not changed,
          and one that leaves the configuration stays.
        '';
      };

      erasure_code_profiles = mkOption {
        type = types.attrsOf (types.attrsOf common.value);
        default = {};
        example = lib.literalExpression ''{ec42 = {k = 4; m = 2; crush-failure-domain = "host";};}'';
        description = ''
          Erasure code profiles, as `ceph osd erasure-code-profile set <name>
          <key>=<value> ...`. A profile that exists is not changed: declare a
          new one for other values. One that leaves the configuration stays.
        '';
      };

      config = mkOption {
        type = common.sections;
        default = {};
        example = lib.literalExpression ''
          {
            global.osd_pool_default_size = 3;
            osd.osd_max_backfills = 2;
            mgr."mgr/dashboard/ssl" = false;
          }
        '';
        description = ''
          The monitors' central configuration, as `ceph config set <section>
          <option> <value>`, applied to running daemons. The cluster has
          exactly these options: others are unset, except the capacity that
          an OSD measures for itself (`osd_mclock_max_capacity_iops_hdd` or
          `_ssd` in `osd.<n>`) while the cluster has the OSD and no wider
          section that applies to it, such as `osd` or `osd/class:ssd`,
          declares the option. A section for a location, such as
          `osd/host:a`, counts as applying to every OSD. The values are in
          the Nix store: keep secrets out of them.
        '';
      };

      mgr.modules = mkOption {
        type = types.listOf (types.strMatching "[a-z0-9_]+");
        default = [];
        example = ["dashboard" "prometheus"];
        description = "Manager modules to enable, besides those that are always on. Others are disabled.";
      };

      mgr.dashboard = {
        users = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              password_hash = mkOption {
                type = secretType;
                description = "The bcrypt hash of the user's password, as `mkpasswd --method=bcrypt` prints it.";
              };
              roles = mkOption {
                type = types.nonEmptyListOf (types.strMatching "[a-z0-9-]+");
                default = ["administrator"];
                example = ["read-only"];
                description = "The user's roles, of the dashboard's own or of those made in it.";
              };
              enabled = mkOption {
                type = types.bool;
                default = true;
                description = "Whether the user may sign in.";
              };
              name = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "The user's full name.";
              };
              email = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "The user's e-mail address.";
              };
            };
          });
          default = {};
          description = "The dashboard's users, by their names. The dashboard has exactly these: others are removed. Declaring one enables the manager module `dashboard`.";
        };
        ssl.cert = mkOption {
          type = types.nullOr secretType;
          default = null;
          example = lib.literalExpression ''top.config.idr.secrets."tls-storage-''${meta.id}".certificate.cert'';
          description = "The certificate chain that the dashboard serves with. Without one, set `cluster.config.mgr.\"mgr/dashboard/ssl\" = false`.";
        };
        ssl.certKey = mkOption {
          type = types.nullOr secretType;
          default = null;
          description = "The certificate's private key, an RSA key: the dashboard takes no other.";
        };
      };

      pools = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            type = mkOption {
              type = types.enum ["replicated" "erasure"];
              default = "replicated";
              description = "The pool's type, which it keeps.";
            };
            erasure_code_profile = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "The erasure code profile of an erasure-coded pool, which it keeps.";
            };
            application = mkOption {
              type = types.attrsOf (types.attrsOf types.str);
              default = {};
              example = {rbd = {};};
              description = "The applications that use the pool, each with its metadata.";
            };
            quota = {
              max_bytes = mkOption {
                type = bound sizeType;
                default = null;
                example = "100G";
                description = "How much the pool may hold, as `ceph osd pool set-quota <pool> max_bytes`, in mebibytes, gibibytes or tebibytes, or `\"unlimited\"`; left as it is when null.";
              };
              max_objects = mkOption {
                type = bound types.ints.positive;
                default = null;
                description = "How many objects the pool may hold, as `ceph osd pool set-quota <pool> max_objects`, or `\"unlimited\"`; left as it is when null.";
              };
            };
            properties = mkOption {
              type = types.attrsOf common.value;
              default = {};
              example = {
                size = 3;
                pg_autoscale_mode = "on";
              };
              description = "The pool's properties, as `ceph osd pool set <pool> <property> <value>`.";
            };
          };
        });
        default = {};
        description = ''
          The cluster's pools. A pool that leaves the configuration stays in
          the cluster with its data, for the administrator.
        '';
      };

      existing_pool_properties = mkOption {
        type = types.attrsOf (types.attrsOf common.value);
        default = {};
        example = lib.literalExpression ''{".mgr".crush_rule = "replicated-ssd";}'';
        description = ''
          Properties of pools that Ceph makes itself, such as `.mgr`, as
          `ceph osd pool set` takes them, by the pool's name. A pool that is
          not there yet gets them when Ceph has made it. The pool, its other
          properties and its quota stay Ceph's, also when an entry leaves.
        '';
      };

      fs = mkOption {
        type = let
          subvolumes = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                size = mkOption {
                  type = bound sizeType;
                  default = null;
                  example = "50G";
                  description = "The subvolume's quota, in mebibytes, gibibytes or tebibytes, or `\"unlimited\"`. It grows to a larger size, and is not set below what the subvolume holds.";
                };
                namespace_isolated = mkOption {
                  type = types.bool;
                  default = false;
                  description = "Whether a new subvolume keeps its objects in a RADOS namespace of its own, which the capabilities of its clients can name; in a group, `fsvolumens__<group>_<subvolume>`.";
                };
              };
            });
            default = {};
            description = "Subvolumes by their names. A subvolume is at `/volumes/<group>/<subvolume>`, and at `/volumes/_nogroup/<subvolume>` without a group.";
          };
        in
          types.attrsOf (types.submodule {
            options = {
              metadata_pool = mkOption {
                type = types.str;
                description = "The filesystem's metadata pool, one of `pools`.";
              };
              data_pools = mkOption {
                type = types.nonEmptyListOf types.str;
                description = "The filesystem's data pools, of `pools`; the first is its default. Pools are added, never removed.";
              };
              subvolumes = subvolumes;
              subvolume_groups = mkOption {
                type = types.attrsOf (types.submodule {options = {inherit subvolumes;};});
                default = {};
                description = "The filesystem's subvolume groups, with their subvolumes.";
              };
              mirroring = mkOption {
                type = types.nullOr (types.submodule {
                  options = {
                    peers = mkOption {
                      type = types.attrsOf (types.submodule {
                        options = {
                          client = mkOption {
                            type = types.strMatching "client\\.[A-Za-z0-9_-]+";
                            example = "client.mirror-remote";
                            description = "The entity of the other cluster as which this cluster's CephFS mirrors and managers reach it.";
                          };
                          fs = mkOption {
                            type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                            description = "The other cluster's filesystem that takes the snapshots.";
                          };
                        };
                      });
                      default = {};
                      description = "The clusters that the filesystem's snapshots go to, by their site names: the names of `idr.ceph.peers` on the machines with this cluster's managers and CephFS mirrors. The filesystem has exactly these peers.";
                    };
                    directories = mkOption {
                      type = types.listOf (types.strMatching "/|(/[A-Za-z0-9._+@=-]+)+");
                      default = [];
                      example = ["/projects"];
                      description = "The directories whose snapshots go to the peers. The filesystem mirrors exactly these.";
                    };
                  };
                });
                default = null;
                description = "The filesystem's snapshot mirroring, through the manager module `mirroring`, which it enables. A filesystem whose mirroring leaves the configuration keeps its peers and directories. Once no filesystem declares mirroring, the module is disabled.";
              };
              snap_schedules = mkOption {
                type = types.attrsOf (types.submodule {
                  options = {
                    schedules = mkOption {
                      type = types.nonEmptyListOf (types.coercedTo types.str (repeat: {inherit repeat;}) (types.submodule {
                        options = {
                          repeat = mkOption {
                            type = types.strMatching "[1-9][0-9]*[hdwMy]";
                            example = "1h";
                            description = "The period between snapshots: a number of hours (`h`), days (`d`), weeks (`w`), months (`M`) or years (`y`).";
                          };
                          start = mkOption {
                            type = types.nullOr (types.strMatching "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}");
                            default = null;
                            example = "2026-01-01T03:00:00";
                            description = "The time from which the periods count, in UTC; the midnight before the schedule was made when null.";
                          };
                        };
                      }));
                      example = ["1h" "1d"];
                      description = "The directory's schedules, each a period or a period with its start.";
                    };
                    retention = mkOption {
                      type = types.addCheck (types.attrsOf types.ints.positive) (set: lib.all (unit: lib.elem unit ["n" "m" "h" "d" "w" "M" "y"]) (lib.attrNames set));
                      default = {};
                      example = {
                        h = 24;
                        d = 7;
                      };
                      description = "How many snapshots the schedules keep: the last `n`, or one for each of so many hours (`h`), days (`d`), weeks (`w`), months (`M`) and years (`y`).";
                    };
                  };
                });
                default = {};
                example = lib.literalExpression ''{"/projects" = {schedules = ["1h"]; retention.h = 24;};}'';
                description = "Snapshot schedules by the directories that they take snapshots of, as `ceph fs snap-schedule`. A subvolume's directory is `/volumes/<group>/<subvolume>`. Schedules that leave the configuration are removed; their snapshots stay.";
              };
              properties = mkOption {
                type = types.attrsOf common.value;
                default = {};
                example = {
                  max_mds = 2;
                  standby_count_wanted = 1;
                };
                description = "The filesystem's settings, as `ceph fs set <filesystem> <setting> <value>`.";
              };
            };
          });
        default = {};
        description = ''
          The cluster's CephFS filesystems. One that leaves the configuration
          keeps its data, but is taken down and refuses clients, until it is
          declared again.
        '';
      };

      rbd = mkOption {
        type = let
          images = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                size = mkOption {
                  type = types.strMatching "[1-9][0-9]*[MGT]";
                  example = "20G";
                  description = "The image's size, in mebibytes, gibibytes or tebibytes. An image grows to a larger size and is never shrunk.";
                };
                features = mkOption {
                  type = types.listOf (types.strMatching "[a-z0-9-]+");
                  default = [];
                  example = ["layering" "exclusive-lock"];
                  description = "The features of a new image; Ceph's defaults when empty. An image that a client mounts needs `exclusive-lock`, which is among the defaults.";
                };
                snapshots = mkOption {
                  type = types.attrsOf (types.submodule {
                    options.protected = mkOption {
                      type = types.bool;
                      default = false;
                      description = "Whether the snapshot is protected from removal. A snapshot with clones is protected either way.";
                    };
                  });
                  default = {};
                  example = {base = {};};
                  description = "The image's snapshots, by their names. A snapshot is taken once, of the image as it is then, and stays when it leaves the configuration.";
                };
                parent = mkOption {
                  type = types.nullOr (types.submodule {
                    options = {
                      pool = mkOption {
                        type = types.nullOr types.str;
                        default = null;
                        description = "The pool of the parent image; the clone's own when null.";
                      };
                      namespace = mkOption {
                        type = types.nullOr types.str;
                        default = null;
                        description = "The RBD namespace of the parent image, if it is in one.";
                      };
                      image = mkOption {
                        type = types.str;
                        description = "The parent image.";
                      };
                      snapshot = mkOption {
                        type = types.str;
                        description = "The parent image's snapshot, one of its declared `snapshots`.";
                      };
                    };
                  });
                  default = null;
                  example = {
                    image = "golden";
                    snapshot = "base";
                  };
                  description = "The snapshot that a new image is a clone of. An image that exists stays what it is.";
                };
                mirroring = mkOption {
                  type = types.nullOr (types.enum ["snapshot" "journal"]);
                  default = null;
                  description = "Whether the image replicates to the pool's peers, by mirror snapshots or by its journal, in a pool that mirrors in `image` mode. An image's mirroring stays once it is on: turned off, the other cluster would remove its copy.";
                };
              };
            });
            default = {};
            description = "RBD images by their names.";
          };
          trash_purge_schedules = mkOption {
            type = types.listOf (types.coercedTo types.str (interval: {inherit interval;}) (types.submodule {
              options = {
                interval = mkOption {
                  type = types.strMatching "[1-9][0-9]*[dhm]";
                  example = "1d";
                  description = "The period between purges: a number of days (`d`), hours (`h`) or minutes (`m`).";
                };
                start_time = mkOption {
                  type = types.nullOr (types.strMatching "[0-9]{2}:[0-9]{2}:00([+-][0-9]{2}:[0-9]{2})?");
                  default = null;
                  example = "02:00:00";
                  description = "The time of day from which the periods count.";
                };
              };
            }));
            default = [];
            example = ["1d"];
            description = "When the images in the trash that have passed their time are removed, as `rbd trash purge schedule`. Schedules that leave the configuration are removed.";
          };
        in
          types.attrsOf (types.submodule {
            options = {
              inherit images trash_purge_schedules;
              namespaces = mkOption {
                type = types.attrsOf (types.submodule {options = {inherit images trash_purge_schedules;};});
                default = {};
                description = "The pool's RBD namespaces, with their images.";
              };
              mirroring = mkOption {
                type = types.nullOr (types.submodule {
                  options = {
                    mode = mkOption {
                      type = types.enum ["image" "pool"];
                      default = "image";
                      description = "Whether the images that declare `mirroring` replicate (`image`), or all images with journaling (`pool`).";
                    };
                    peers = mkOption {
                      type = types.attrsOf (types.submodule {
                        options = {
                          client = mkOption {
                            type = types.strMatching "client\\.[A-Za-z0-9._-]+";
                            example = "client.rbd-mirror-peer";
                            description = "The entity of the other cluster as which this cluster's RBD mirrors reach it.";
                          };
                          direction = mkOption {
                            type = types.enum ["rx-only" "rx-tx"];
                            default = "rx-tx";
                            description = "Whether this cluster only takes images from the peer (`rx-only`), or also gives its own.";
                          };
                        };
                      });
                      default = {};
                      description = "The clusters that the pool mirrors with, by their site names: the names of `idr.ceph.peers` on the machines with this cluster's RBD mirrors. The pool has exactly these peers.";
                    };
                    snapshot_schedules = mkOption {
                      type = types.listOf (types.coercedTo types.str (interval: {inherit interval;}) (types.submodule {
                        options = {
                          interval = mkOption {
                            type = types.strMatching "[1-9][0-9]*[dhm]";
                            example = "1h";
                            description = "The period between mirror snapshots: a number of days (`d`), hours (`h`) or minutes (`m`).";
                          };
                          start_time = mkOption {
                            type = types.nullOr (types.strMatching "[0-9]{2}:[0-9]{2}:00([+-][0-9]{2}:[0-9]{2})?");
                            default = null;
                            description = "The time of day from which the periods count.";
                          };
                        };
                      }));
                      default = [];
                      example = ["1h"];
                      description = "When the pool's images that mirror by snapshots get a mirror snapshot, which the other cluster then takes.";
                    };
                  };
                });
                default = null;
                description = "The pool's RBD mirroring. A pool whose mirroring leaves the configuration keeps its mode, its peers and the mirroring of its images, but its mirror snapshot schedules are removed, so the other cluster gets no new snapshots.";
              };
            };
          });
        default = {};
        example = lib.literalExpression ''{rbd.images.vm1.size = "20G";}'';
        description = ''
          RBD images and namespaces, by their pools, of `pools`. Those that
          leave the configuration stay in the cluster with their data.
        '';
      };
    };

    cluster.rgw.realm = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,62}");
      default = null;
      example = "storage";
      description = ''
        The gateways' realm. With it, the cluster has the realm, the zone
        group and the zone under their declared names, the gateways serve
        that zone, and what `zonegroup.settings` and `zone.settings` set
        is the realm's current period. The zone group and zone that a
        gateway made as `default` take the declared names, and keep their
        pools. Without a realm, the gateways keep what they have. A
        realm, zone group or zone that leaves the configuration stays.
      '';
    };
    cluster.rgw.zonegroup = siteOption "zonegroup" (lib.literalExpression ''
      {
        placement_targets = [
          {name = "cold"; tags = []; storage_classes = ["STANDARD"];}
        ];
      }
    '');
    cluster.rgw.zone =
      siteOption "zone" (lib.literalExpression ''
        {
          placement_pools = [
            {
              key = "cold";
              val = {
                index_pool = "main.rgw.cold.index";
                data_extra_pool = "main.rgw.cold.non-ec";
                storage_classes.STANDARD.data_pool = "main.rgw.cold.data";
              };
            }
          ];
        }
      '')
      // {
        endpoints = mkOption {
          type = types.listOf (types.strMatching "https?://[]A-Za-z0-9.:[-]+/?");
          default = [];
          example = ["http://b2b2b2b2b2b2.mesh"];
          description = "Where the zone's gateways serve, for the realm's other zones, which sync from them; of the master zone, also where its zone group serves.";
        };
        system_key = mkOption {
          type = types.nullOr (types.submodule {
            options = {
              access_key = mkOption {
                type = types.strMatching "[A-Za-z0-9]+";
                description = "The access key of a system user of the master zone, of `users` there, with `system = true`.";
              };
              secret_key = mkOption {
                type = top.idr-lib.types.sharedSecret;
                description = "Its secret key.";
              };
            };
          });
          default = null;
          description = "The key as which the zone's gateways sync with the realm's other zones, the same in every zone.";
        };
      };

    cluster.rgw.master = mkOption {
      type = types.nullOr (types.strMatching "https?://[]A-Za-z0-9.:[-]+/?");
      default = null;
      example = "http://b2b2b2b2b2b2.mesh";
      description = ''
        Where the realm's master zone serves, when this cluster's zone is
        another zone of the realm, in another cluster: the zone then pulls
        the realm and joins the zone group, which the master's cluster
        declares. Users, accounts, roles and buckets are the master's, and
        sync to this zone.
      '';
    };

    cluster.rgw.users = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          display_name = mkOption {
            type = types.strMatching "[^\n]+";
            default = name;
            description = "The user's display name.";
          };
          email = mkOption {
            type = types.nullOr (types.strMatching "[^\n]+");
            default = null;
            description = "The user's email address.";
          };
          max_buckets = mkOption {
            type = types.nullOr types.int;
            default = null;
            description = "How many buckets the user may have. When null, a new user gets the gateway's default, and a user that exists keeps what it has.";
          };
          user_quota = quotaOption "all of the user's buckets together";
          bucket_quota = quotaOption "each of the user's buckets";
          account = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "The account, of `accounts`, that the user is of. A user that is of an account stays in one.";
          };
          system = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the user is a system user, as the zones of a realm sync: its key is the zones' `system_key`.";
          };
          account_root = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the user is the root of its account, which may do everything in it.";
          };
          managed_policies = mkOption {
            type = types.listOf (types.strMatching "arn:[A-Za-z0-9:/._+=,@-]+");
            default = [];
            example = ["arn:aws:iam::aws:policy/AmazonS3FullAccess"];
            description = "The managed policies of a user that is of an account, by their ARNs. The user has exactly these.";
          };
          keys = mkOption {
            type = types.attrsOf secretType;
            default = {};
            example = lib.literalExpression ''{AKIAEXAMPLE = {sopsFile = ./s3.enc.json; key = "secret";};}'';
            description = "The user's S3 keys: the secret key of each access key, of letters, digits and `+/=_-`. The user has exactly these keys.";
          };
        };
      }));
      default = {};
      description = ''
        The users of the RADOS gateways, by their IDs. A user that leaves the
        configuration keeps its buckets and objects, but is suspended and
        loses its keys, until it is declared again.
      '';
    };

    cluster.rgw.endpoint = mkOption {
      type = types.nullOr (types.strMatching "https?://[]A-Za-z0-9.:[-]+/?");
      default = null;
      example = "http://b2b2b2b2b2b2.mesh";
      description = "A gateway's S3 endpoint, through which the monitors' machines make `buckets`. The cluster's service reaches it on the mesh: name a gateway's `clients.<name>.meshId`.";
    };

    cluster.rgw.buckets = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          owner = mkOption {
            type = types.str;
            description = "The user, of `users`, that makes the bucket and owns it; it needs a key. A bucket that exists keeps its owner.";
          };
          versioning = mkOption {
            type = types.nullOr types.bool;
            default = null;
            description = "Whether the bucket keeps the versions of its objects. Once enabled, versioning can be suspended, not turned off; left as it is when null.";
          };
          policy = mkOption {
            type = types.nullOr (types.attrsOf types.anything);
            default = null;
            example = lib.literalExpression ''
              {
                Version = "2012-10-17";
                Statement = [{Effect = "Allow"; Principal = "*"; Action = ["s3:GetObject"]; Resource = ["arn:aws:s3:::public/*"];}];
              }
            '';
            description = "The bucket's policy. A bucket has none when null.";
          };
        };
      });
      default = {};
      description = ''
        The gateways' buckets, by their names. A bucket that leaves the
        configuration stays with its objects and policy.
      '';
    };
    cluster.rgw.accounts = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          id = mkOption {
            type = types.strMatching "RGW[0-9]{17}";
            example = "RGW11111111111111111";
            description = "The account's ID: `RGW` and 17 digits. It names the account to S3, and does not change.";
          };
          email = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "The account's e-mail address.";
          };
          limits = mkOption {
            type = types.attrsOf types.int;
            default = {};
            example = {
              max_users = 100;
              max_buckets = 1000;
            };
            description = "The account's limits: `max_users`, `max_roles`, `max_groups`, `max_access_keys` and `max_buckets`.";
          };
        };
      });
      default = {};
      description = ''
        The gateways' accounts, by their names: each has users, roles and
        buckets of its own, and IAM policies say what its users may do. An
        account that leaves the configuration stays.
      '';
    };

    cluster.rgw.roles = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          name = mkOption {
            type = types.strMatching "[A-Za-z0-9][A-Za-z0-9.-]{0,63}";
            default = name;
            description = "The role's name.";
          };
          account = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "The account, of `accounts`, that the role is of.";
          };
          path = mkOption {
            type = types.strMatching "/([A-Za-z0-9._-]+/)*";
            default = "/";
            description = "The path of a new role.";
          };
          assume_role_policy = mkOption {
            type = types.attrsOf types.anything;
            example = lib.literalExpression ''
              {
                Version = "2012-10-17";
                Statement = [{Effect = "Allow"; Principal.AWS = ["arn:aws:iam::RGW11111111111111111:user/app"]; Action = ["sts:AssumeRole"];}];
              }
            '';
            description = "The policy document that says who may take the role.";
          };
          max_session_duration = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "How long a session with the role may last, in seconds.";
          };
          policies = mkOption {
            type = types.attrsOf (types.attrsOf types.anything);
            default = {};
            description = "The role's own policy documents, by their names. The role has exactly these.";
          };
        };
      }));
      default = {};
      description = ''
        The gateways' roles, which users take through STS. Of an account,
        or of none, that declares roles, a role that is not declared is
        removed; elsewhere roles are left.
      '';
    };

    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          name = mkOption {
            type = types.str;
            readOnly = true;
            internal = true;
            default = name;
            description = "The attribute name under which the client module declares its options.";
          };
          entity = mkOption {
            type = common.entity;
            default = "client.${name}";
            description = "The client's cephx entity.";
          };
          meshId = mkOption {
            type = common.meshId;
            description = "The mesh ID of the service that uses the cluster as this client.";
          };
          psk = mkOption {
            type = secretType;
            description = "WireGuard preshared key between the cluster and the client's service.";
          };
          key = mkOption {
            type = secretType;
            description = "The client's cephx key.";
          };
          caps = mkOption {
            type = types.attrsOf types.str;
            example = {
              mon = "profile rbd";
              osd = "profile rbd pool=rbd";
            };
            description = "The client's capabilities.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the client's service to import, with the mesh
              service module: it peers the service with the cluster and gives
              it a ceph.conf and the client's keyring. The PSK and the key
              must then be secret sources, which the service's machine reads.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          cluster = {
            inherit meshId fsid;
            inherit (cfg) mons package;
            inherit (cfg.cluster) rgw;
            settings = let
              # Ceph reads the white space in an option's name as an underscore.
              declared = lib.mapAttrs (_: lib.mapAttrs' (name: lib.nameValuePair (lib.concatStringsSep "_" (lib.filter (part: part != "") (lib.splitString " " name))))) (lib.filterAttrs (section: _: lib.elem section ["global" "client" cfg.clients.${name}.entity]) cfg.settings);
            in
              # A RADOS gateway serves HTTP at its mesh name, unless a section
              # that it reads says where.
              lib.recursiveUpdate
              (lib.optionalAttrs (lib.hasPrefix "client.rgw." cfg.clients.${name}.entity) {
                ${cfg.clients.${name}.entity} =
                  lib.optionalAttrs (lib.all (section: (declared.${section}.rgw_frontends or null) == null) ["client" "global"]) {rgw_frontends = "beast endpoint=[::]:80";}
                  # A gateway serves the declared zone of the declared realm.
                  // lib.optionalAttrs (cfg.cluster.rgw.realm != null) {
                    rgw_realm = cfg.cluster.rgw.realm;
                    rgw_zonegroup = cfg.cluster.rgw.zonegroup.name;
                    rgw_zone = cfg.cluster.rgw.zone.name;
                  };
              })
              declared;
            secretSettings = lib.filterAttrs (section: _: lib.elem section ["client" cfg.clients.${name}.entity]) cfg.secretSettings;
          };
          client = cfg.clients.${name};
        };
      }));
      default = {};
      description = ''
        Services that use the cluster, each as a cephx entity of its own.
        A client that leaves the configuration loses its access.
      '';
    };
  };

  config = {
    assertions =
      [
        {
          assertion = fsid != null && builtins.match "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" (toString fsid) != null;
          message = "idr.ceph.settings.global.fsid of ${unit} must be the cluster's UUID.";
        }
        {
          assertion = common.singleLine cfg.settings && common.singleLine (lib.mapAttrs (_: lib.mapAttrs (_: _: "")) cfg.secretSettings) && common.singleLine cfg.cluster.config;
          message = "idr.ceph.settings, idr.ceph.secretSettings and idr.ceph.cluster.config of ${unit}: sections, options and values are single lines.";
        }
        {
          assertion = lib.all (section: lib.elem section (["client"] ++ map (c: c.entity) (lib.attrValues cfg.clients))) (lib.attrNames cfg.secretSettings);
          message = "idr.ceph.secretSettings of ${unit}: only clients read options with secret values, in the section `client` or a declared client's entity, as `client.rgw.a`.";
        }
        {
          assertion = cfg.mons != [] && lib.allUnique cfg.mons;
          message = "idr.ceph.mons of ${unit} lists each of the cluster's monitors once.";
        }
        {
          # The service's monitors would share its one address and port.
          assertion = lib.length (lib.attrNames cfg.daemons.mon) <= 1;
          message = "idr.ceph.daemons.mon of ${unit}: a machine runs one of the cluster's monitors, not several.";
        }
        {
          assertion = !hasMons || (cfg.keys.mon != null && cfg.keys.admin != null);
          message = "idr.ceph.keys.mon and idr.ceph.keys.admin of ${unit} are required on a machine with monitors.";
        }
        {
          assertion = !autoControl || (cfg.daemons.mon == {} && cfg.daemons.mgr == {} && config.idr.mesh.instanceName != null && lib.all (id: managers ? ${id}) cfg.mons);
          message = "idr.ceph.daemons.autoControl of ${unit} needs idr.mesh.instanceName, a cluster.auth.\"mgr.<id>\".key for every ID in mons, and no explicit daemons.mon or daemons.mgr.";
        }
        {
          assertion = autoMds == [] || (autoControl && lib.allUnique autoMds && lib.all (id: lib.elem id cfg.mons && !(cfg.daemons.mds ? ${id})) autoMds);
          message = "idr.ceph.daemons.autoMds of ${unit} needs autoControl and distinct IDs from mons that are not also in daemons.mds.";
        }
        {
          assertion = automatic == [] || (config.idr.mesh.instanceName != null && cfg.cluster.auth ? ${bootstrap});
          message = "idr.ceph.daemons.autoOsd of ${unit} needs idr.mesh.instanceName and cluster.auth.\"${bootstrap}\".key.";
        }
        {
          assertion = lib.all (daemon: daemon.kind == "mon" || entities ? ${daemon.entity}) fixed;
          message = "idr.ceph.daemons of ${unit}: each manager, OSD and metadata server needs its key in idr.ceph.cluster.auth.";
        }
        {
          assertion = lib.all (name: builtins.match "(mgr|osd|mds|client)\\.[A-Za-z0-9][A-Za-z0-9._-]{0,62}" name != null) entityNames && !(cfg.cluster.auth ? "client.admin") && lib.all (client: client.entity != "client.admin") (lib.attrValues cfg.clients);
          message = "idr.ceph.cluster.auth of ${unit}: entities are named as mgr.<id>, osd.<number>, mds.<id> or client.<name>; mon. and client.admin are in idr.ceph.keys.";
        }
        {
          assertion = lib.all (osd: builtins.match "1dce0001-....-8.*" osd.uuid == null) (lib.attrValues cfg.cluster.osds);
          message = "idr.ceph.cluster.osds of ${unit}: UUIDs starting with 1dce0001-xxxx-8 are reserved for automatic OSDs.";
        }
        {
          assertion = lib.all (id: builtins.match common.osdId id != null) (lib.attrNames cfg.daemons.osd ++ lib.attrNames cfg.cluster.osds);
          message = "idr.ceph of ${unit}: OSDs are named by their numbers.";
        }
        {
          assertion = lib.all (entity: lib.all (cap: !(lib.hasInfix "\n" cap)) (lib.attrValues entity.caps)) (lib.attrValues entities);
          message = "idr.ceph of ${unit}: capabilities are single lines.";
        }
        {
          # Ceph reads spaces and dashes in an option's name as underscores.
          assertion = lib.all (options: lib.all (name: !(lib.elem (lib.concatStringsSep "_" (lib.filter (part: part != "") (lib.splitString "_" (lib.replaceStrings [" " "-" "\t"] ["_" "_" "_"] name)))) reserved)) (lib.attrNames options)) (lib.attrValues cfg.settings ++ lib.attrValues cfg.secretSettings);
          message = "idr.ceph.settings and secretSettings of ${unit}: idr sets the daemons' directories and devices (${lib.concatStringsSep ", " reserved}).";
        }
        {
          assertion = lib.all (osd: osd.encryption.key == null || (osd.db == null && osd.wal == null)) (lib.attrValues cfg.daemons.osd);
          message = "idr.ceph.daemons.osd of ${unit}: an encrypted OSD has no separate db or wal device, which would not be encrypted.";
        }
        {
          # They are written into the template of the secrets, whose variables start with `$`.
          assertion =
            lib.all (entity: lib.all (cap: !(lib.hasInfix "$" cap)) (lib.attrNames entity.caps ++ lib.attrValues entity.caps)) (lib.attrValues entities)
            && lib.all (uid: builtins.match "([A-Za-z0-9][A-Za-z0-9_-]{0,62}[$])?[A-Za-z0-9][A-Za-z0-9._-]{0,63}" uid != null && builtins.match ".*[$][KRDS][0-9]+([.-].*)?" uid == null) (lib.attrNames cfg.cluster.rgw.users)
            && lib.all (user: lib.all (access: builtins.match "[A-Za-z0-9]+" access != null) (lib.attrNames user.keys)) (lib.attrValues cfg.cluster.rgw.users);
          message = "idr.ceph of ${unit}: capabilities have no `$`; gateway users are named with letters, digits and `._-`, starting with a letter or digit, after their tenant and a `$` if they have one, and not as a variable of the secrets (`K1`, `R1`); their access keys with letters and digits.";
        }
        {
          assertion = lib.all (entity: entity.caps != {}) (lib.attrValues entities);
          message = "idr.ceph of ${unit}: each entity and client has capabilities.";
        }
        {
          assertion = lib.allUnique (map (disk: disk.device) (lib.attrValues cfg.daemons.autoOsd) ++ lib.concatMap (osd: lib.filter (path: path != null) [osd.device osd.db osd.wal]) (lib.attrValues cfg.daemons.osd));
          message = "idr.ceph.daemons.osd of ${unit}: each OSD has devices of its own, also for its RocksDB and write-ahead log.";
        }
        {
          assertion = lib.allUnique (lib.mapAttrsToList (_: client: client.entity) cfg.clients) && lib.all (client: !(cfg.cluster.auth ? ${client.entity})) (lib.attrValues cfg.clients);
          message = "idr.ceph.clients of ${unit}: each client has an entity of its own, which idr.ceph.cluster.auth does not declare.";
        }
        {
          assertion = cfg.cluster.rgw.realm == null || (cfg.cluster.rgw.zonegroup.name != null && cfg.cluster.rgw.zone.name != null);
          message = "idr.ceph.cluster.rgw of ${unit}: a realm has a zone group and a zone: name both.";
        }
        {
          # The unit that applies the declaration reads these names, and
          # takes no others.
          assertion = let
            named = name: builtins.match "[A-Za-z0-9][A-Za-z0-9._/:$-]{0,127}" name != null;
            within = set: lib.all named (lib.attrNames set);
            imagesNamed = images: within images && lib.all (image: within image.snapshots) (lib.attrValues images);
          in
            within cfg.cluster.config
            && lib.all within (lib.attrValues cfg.cluster.config)
            && within cfg.cluster.pools
            && lib.all within (lib.attrValues cfg.cluster.existing_pool_properties)
            && lib.all (pool: within pool.properties && within pool.application && lib.all within (lib.attrValues pool.application) && (pool.erasure_code_profile == null || named pool.erasure_code_profile)) (lib.attrValues cfg.cluster.pools)
            && within cfg.cluster.crush.rules
            && within cfg.cluster.erasure_code_profiles
            && lib.all within (lib.attrValues cfg.cluster.erasure_code_profiles)
            && within cfg.cluster.fs
            && lib.all (fs: within fs.properties && named fs.metadata_pool && lib.all named fs.data_pools && within fs.subvolumes && within fs.subvolume_groups && lib.all (group: within group.subvolumes) (lib.attrValues fs.subvolume_groups)) (lib.attrValues cfg.cluster.fs)
            && within cfg.cluster.rbd
            && lib.all (pool: imagesNamed pool.images && within pool.namespaces && lib.all (namespace: imagesNamed namespace.images) (lib.attrValues pool.namespaces)) (lib.attrValues cfg.cluster.rbd);
          message = "idr.ceph.cluster of ${unit}: sections, options, pools, properties, rules, profiles, filesystems, subvolumes, namespaces, images and their snapshots are named with letters, digits and `._/:$-`, starting with a letter or digit, as `osd_pool_default_size`.";
        }
        {
          assertion = lib.all (name: !(lib.hasPrefix "-" name) && builtins.match "[^[:cntrl:]]+" name != null && !(cfg.cluster.pools ? ${name})) (lib.attrNames cfg.cluster.existing_pool_properties);
          message = "idr.ceph.cluster.existing_pool_properties of ${unit}: name a pool that Ceph makes itself, not a declared one, without a leading `-` and on one line.";
        }
        {
          # Ceph names an isolated subvolume's RADOS namespace after its
          # group and its name, joined with `_`.
          assertion = lib.all (fs:
            lib.allUnique (
              map (name: "_nogroup_${name}") (lib.attrNames (lib.filterAttrs (_: s: s.namespace_isolated) fs.subvolumes))
              ++ lib.concatLists (lib.mapAttrsToList (group: inner: map (name: "${group}_${name}") (lib.attrNames (lib.filterAttrs (_: s: s.namespace_isolated) inner.subvolumes))) fs.subvolume_groups)
            )) (lib.attrValues cfg.cluster.fs);
          message = "idr.ceph.cluster.fs of ${unit}: two isolated subvolumes of a filesystem would share a RADOS namespace, as the groups and names `a_b`/`c` and `a`/`b_c` do: rename one.";
        }
        {
          assertion = lib.all (pool: cfg.cluster.pools ? ${pool}) (lib.attrNames cfg.cluster.rbd);
          message = "idr.ceph.cluster.rbd of ${unit}: declare each of its pools in idr.ceph.cluster.pools too.";
        }
        {
          assertion = let
            rgw = cfg.cluster.rgw;
          in
            rgw.master
            == null
            || (rgw.realm != null && rgw.zone.system_key != null && rgw.zone.endpoints != [] && rgw.zonegroup.settings == {} && rgw.users == {} && rgw.accounts == {} && rgw.roles == {} && rgw.buckets == {});
          message = "idr.ceph.cluster.rgw of ${unit}: a zone that is not the realm's master declares its realm, endpoints and system key, and neither zone group settings, users, accounts, roles nor buckets, which are the master's.";
        }
        {
          assertion = lib.all (pool: lib.all (image: image.mirroring == null || (pool.mirroring != null && pool.mirroring.mode == "image")) (lib.attrValues pool.images) && lib.all (namespace: lib.all (image: image.mirroring == null) (lib.attrValues namespace.images)) (lib.attrValues pool.namespaces)) (lib.attrValues cfg.cluster.rbd);
          message = "idr.ceph.cluster.rbd of ${unit}: an image that declares `mirroring` is in no namespace, in a pool that mirrors in `image` mode.";
        }
        {
          assertion = lib.all (peer: peer.meshId != meshId && lib.all (mon: builtins.match common.daemonId mon != null) peer.mons) (lib.attrValues cfg.peers) && lib.all (site: builtins.match "[A-Za-z0-9][A-Za-z0-9_-]{0,62}" site != null) (lib.attrNames cfg.peers);
          message = "idr.ceph.peers of ${unit}: a peer is another cluster, with monitors of IDs of letters, digits, `_` and `-`, under a site name of letters, digits, `_` and `-`.";
        }
        {
          assertion =
            (cfg.cluster.rgw.buckets == {} || cfg.cluster.rgw.endpoint != null)
            && lib.all (bucket: (cfg.cluster.rgw.users.${bucket.owner} or {keys = {};}).keys != {}) (lib.attrValues cfg.cluster.rgw.buckets)
            && lib.all (name: builtins.match "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]" name != null) (lib.attrNames cfg.cluster.rgw.buckets);
          message = "idr.ceph.cluster.rgw.buckets of ${unit}: set `endpoint`, give each bucket an owner of `users` with a key, and name buckets with 3 to 63 lowercase letters, digits, dots and hyphens.";
        }
        {
          assertion =
            lib.all (user: (user.account == null || cfg.cluster.rgw.accounts ? ${user.account}) && (user.account != null || (!user.account_root && user.managed_policies == []))) (lib.attrValues cfg.cluster.rgw.users)
            && lib.all (role: role.account == null || cfg.cluster.rgw.accounts ? ${role.account}) (lib.attrValues cfg.cluster.rgw.roles)
            && lib.allUnique (lib.mapAttrsToList (_: account: account.id) cfg.cluster.rgw.accounts)
            && lib.allUnique (lib.mapAttrsToList (_: role: [role.account role.name]) cfg.cluster.rgw.roles);
          message = "idr.ceph.cluster.rgw of ${unit}: a user's or role's account is one of `accounts`, each with an ID of its own; only a user of an account is its root or has managed policies; and a role's name is its own in its account.";
        }
        {
          assertion = lib.all (uid: let user = cfg.cluster.rgw.users.${uid}; in user.account == null || (builtins.match "[A-Za-z0-9_+=,.@-]+" user.display_name != null && !(lib.hasInfix "$" uid))) (lib.attrNames cfg.cluster.rgw.users);
          message = "idr.ceph.cluster.rgw.users of ${unit}: a user of an account has no tenant, and a display name of letters, digits and `_+=,.@-`, as IAM names users.";
        }
        {
          assertion = lib.all (account: lib.all (limit: lib.elem limit ["max_users" "max_roles" "max_groups" "max_access_keys" "max_buckets"]) (lib.attrNames account.limits)) (lib.attrValues cfg.cluster.rgw.accounts);
          message = "idr.ceph.cluster.rgw.accounts of ${unit}: an account's limits are `max_users`, `max_roles`, `max_groups`, `max_access_keys` and `max_buckets`.";
        }
        {
          assertion = lib.all (rule: !(rule.erasure_code_profile != null && rule.steps != null) && (rule.erasure_code_profile == null || cfg.cluster.erasure_code_profiles ? ${rule.erasure_code_profile})) (lib.attrValues cfg.cluster.crush.rules);
          message = "idr.ceph.cluster.crush.rules of ${unit}: a rule has `steps` or an `erasure_code_profile`, of `erasure_code_profiles`, not both.";
        }
        {
          assertion = lib.all (image:
            image.parent
            == null
            || lib.any (other: other.namespace == image.parent.namespace && other.name == image.parent.image && lib.any (snapshot: snapshot.name == image.parent.snapshot) other.snapshots) (declaredData.rbd.${image.parent.pool} or {images = [];}).images)
          (lib.concatMap (pool: pool.images) (lib.attrValues declaredData.rbd));
          message = "idr.ceph.cluster.rbd of ${unit}: declare the snapshot that an image is a clone of, in `snapshots` of its parent image.";
        }
        {
          assertion = (board.ssl.cert == null) == (board.ssl.certKey == null);
          message = "idr.ceph.cluster.mgr.dashboard.ssl of ${unit}: set both the certificate and its key.";
        }
        {
          assertion = lib.all (name: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" name != null) (lib.attrNames board.users);
          message = "idr.ceph.cluster.mgr.dashboard.users of ${unit}: a user's name has letters, digits and `._-`.";
        }
        {
          assertion = lib.all (fs: lib.all (path: builtins.match "/|(/[^/[:space:]]+)+" path != null) (lib.attrNames fs.snap_schedules)) (lib.attrValues cfg.cluster.fs);
          message = "idr.ceph.cluster.fs of ${unit}: name a directory with snapshot schedules by its path from the filesystem's root, as `/projects`, without spaces.";
        }
      ]
      ++ map (kind: {
        assertion = lib.all (id: builtins.match common.daemonId id != null) (lib.attrNames cfg.daemons.${kind});
        message = "idr.ceph.daemons.${kind} of ${unit}: IDs are letters, digits, `_` and `-`.";
      }) ["mon" "mgr" "mds" "rbd-mirror" "cephfs-mirror" "autoOsd"];

    idr.ceph.cluster.osds = lib.listToAttrs (map (name: lib.nameValuePair (lib.removePrefix "osd." name) {}) (lib.filter (lib.hasPrefix "osd.") (lib.attrNames cfg.cluster.auth)));

    idr.network.restartUnitsOnAddressChange = map (daemon: daemon.unit) local;
    idr.mesh = {
      instanceName = lib.mkIf (autoControl || automatic != []) (lib.mkDefault {generate = true;});
      peers = lib.mkMerge (
        [
          {
            ${meshId} = {
              psk = cfg.psk;
              # The daemons reach each other, and the managers serve their
              # modules to the machines' other instances.
              inbound = top.idr-lib.portRules (daemonPorts ++ managerPorts);
            };
          }
        ]
        # A client reaches the monitors and the daemons.
        ++ lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound = top.idr-lib.portRules daemonPorts;
          };
        })
        cfg.clients
        # This cluster reaches the other clusters' monitors and daemons.
        ++ lib.mapAttrsToList (_: peer: {
          ${peer.meshId} = {
            inherit (peer) psk;
            shared = ["mons"];
          };
        })
        cfg.peers
      );
      shared = ["mons" "roll" "monkey"] ++ lib.optional autoControl "control";
      # The agent reads the monitors' addresses itself.
      reloadOnShared = false;
      # The machines with monitors apply the declaration deployed last, with
      # the keys and certificate that the unit `apply` gives the cluster.
      declarations = lib.mkIf hasMons {
        cluster = {
          lease = "apply";
          file = pkgs.writeText "ceph-${unit}-declaration.json" (builtins.toJSON declaredData);
          secrets = [config.idr.secrets.auth] ++ lib.optionals (board.ssl.cert != null) [config.idr.secrets.dashboard-cert config.idr.secrets.dashboard-key];
        };
      };
      units = map (daemon: daemon.unit) local ++ lib.optional hasMons "apply" ++ lib.optional crash "crash" ++ map (site: "peer-${site}") (lib.attrNames cfg.peers);
    };

    idr.telemetry = lib.mkIf (managerMetrics != null) {
      metrics.mgr = {
        format = "prometheus";
        tcp = managerMetrics;
      };
      alerts.idr-ceph.rules = lib.mapAttrsRecursive (_: lib.mkDefault) managerAlerts;
    };

    idr.secrets =
      lib.listToAttrs (map (daemon: lib.nameValuePair (secretName daemon.entity) (common.keyring daemon.entity entities.${daemon.entity}.key)) (lib.filter (daemon: daemon.kind != "mon") (fixed ++ automatic)))
      // lib.optionalAttrs autoControl (lib.mapAttrs' (id: _: lib.nameValuePair (secretName "mgr.${id}") (common.keyring "mgr.${id}" entities."mgr.${id}".key)) managers)
      // lib.optionalAttrs crash {${secretName "client.crash"} = common.keyring "client.crash" entities."client.crash".key;}
      // lib.mapAttrs' (site: peer: lib.nameValuePair "peer-${site}" (common.keyring peer.entity peer.key)) cfg.peers
      // lib.listToAttrs (map (daemon: lib.nameValuePair "luks-osd-${daemon.id}" daemon.options.encryption.key) (lib.filter sealed local))
      // lib.listToAttrs (map (daemon: lib.nameValuePair "luks-osd-${daemon.id}-previous" daemon.options.encryption.previousKey) (lib.filter (daemon: sealed daemon && daemon.options.encryption.previousKey != null) local))
      // lib.optionalAttrs hasMons {
        # What a new monitor's store starts with.
        mon-keyring = {
          secrets.MON = cfg.keys.mon;
          secrets.ADMIN = cfg.keys.admin;
          template = ''
            [mon.]
            	key = $MON
            	caps mon = "allow *"
            [client.admin]
            	key = $ADMIN
            	caps mds = "allow *"
            	caps mgr = "allow *"
            	caps mon = "allow *"
            	caps osd = "allow *"
          '';
        };
        admin-keyring = common.keyring "client.admin" cfg.keys.admin;
        auth = {
          secrets =
            lib.listToAttrs (lib.imap0 (index: name: lib.nameValuePair "K${toString index}" entities.${name}.key) entityNames)
            // lib.listToAttrs (map (entry: lib.nameValuePair entry.variable entry.secret) gatewayKeys)
            // lib.listToAttrs (map (entry: lib.nameValuePair entry.variable board.users.${entry.name}.password_hash) boardUsers)
            // lib.optionalAttrs (cfg.cluster.rgw.zone.system_key != null) {S0 = cfg.cluster.rgw.zone.system_key.secret_key;};
          template = authTemplate;
        };
      }
      // lib.optionalAttrs (hasMons && board.ssl.cert != null) {
        dashboard-cert = {
          secrets.PEM = board.ssl.cert;
          template = "$PEM";
        };
        dashboard-key = {
          secrets.PEM = board.ssl.certKey;
          template = "$PEM";
        };
      };

    configData =
      {
        "node.json".text = builtins.toJSON nodeData;
        "ceph.conf".text = common.toConf settings;
      }
      // lib.concatMapAttrs (site: peer: {
        "peer-${site}.json".text = builtins.toJSON (peerData site peer);
        "peer-${site}.conf".text = peerConf site peer;
      })
      cfg.peers
      // {
      }
      // lib.optionalAttrs hasMons {
        "cluster.json".text = builtins.toJSON clusterData;
      };

    # The agent keeps ceph.conf current for the machine's daemons.
    process.argv = [node "run" "${directory}/node.json"];

    systemd.service = {
      description = "Ceph on ${unit}";
      wants = ["${unit}-roll.service"];
      serviceConfig = {
        # Recreate the DynamicUser state link before the unit `roll` checks
        # for a monitor store on a machine whose root was reset at boot.
        StateDirectory = lib.mkIf autoControl runtime;
        StateDirectoryMode = lib.mkIf autoControl "0750";
        User = runtime;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0755";
        UMask = "0022";
        RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK"];
        Restart = "always";
        RestartSec = 2;
      };
    };

    idr.secrets-restarts-units =
      lib.optionalAttrs crash {crash = [config.idr.secrets.${secretName "client.crash"}.restartTarget];}
      # It starts anew with a changed key, and so applies it at once: a client
      # whose key was replaced waits for the cluster to take it.
      // lib.optionalAttrs hasMons {apply = map (secret: secret.restartTarget) applied;};

    idr.preset.units.roll.enable = false;
    systemd.services =
      lib.listToAttrs (map (daemon: lib.nameValuePair daemon.unit (daemonUnit daemon)) local)
      // lib.mapAttrs' (site: _:
        lib.nameValuePair "peer-${site}" {
          description = "ceph.conf of the Ceph cluster ${site} for ${unit}";
          serviceConfig = {
            ExecStart = "${node} run ${directory}/peer-${site}.json";
            User = runtime;
            RuntimeDirectory = peerRuntime site;
            RuntimeDirectoryMode = "0755";
            UMask = "0022";
            RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK"];
            Restart = "always";
            RestartSec = 2;
          };
        })
      cfg.peers
      // {
        # Root in the workload's network namespace, outside the workload:
        # reserves the machine's monitor ID, for which its daemons wait, and
        # restarts the daemons that run an older configuration.
        roll = {
          description = "Restarts of the Ceph daemons of ${unit}";
          requires = ["idr-mesh-netns@${unit}.service"];
          after = ["idr-mesh-netns@${unit}.service" "${unit}.service"];
          partOf = ["${unit}.service"];
          serviceConfig = hardening.network {
            DynamicUser = false;
            CapabilityBoundingSet = ["CAP_DAC_OVERRIDE"];
            # Proposals are renamed from drafts into shared on the same mount.
            ReadWritePaths = ["/var/lib/idr-mesh"];
            SystemCallFilter = ["@system-service"];
            ExecStart = "${node} roll ${directory}/node.json";
            ExecStopPost = "${node} stop-roll ${directory}/node.json";
            StateDirectory = rollState;
            StateDirectoryMode = "0700";
            NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
            Restart = "always";
            RestartSec = 5;
          };
        };
      }
      // lib.optionalAttrs crash {
        # Posts the crash reports that the machine's daemons leave.
        crash = let
          keyring = config.idr.secrets.${secretName "client.crash"};
        in {
          description = "Crash reports of the Ceph daemons of ${unit}";
          after = ["${unit}.service" keyring.restartTarget];
          wants = [keyring.restartTarget];
          path = [cfg.package pkgs.coreutils];
          environment.CEPH_ARGS = "-c /run/${runtime}/ceph.conf --keyring ${keyring.path}";
          serviceConfig = {
            ExecStart = "${lib.getExe' cfg.package "ceph-crash"} --path ${state}/crash --name client.crash";
            User = runtime;
            StateDirectory = runtime;
            StateDirectoryMode = "0750";
            SupplementaryGroups = [keyring.group];
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
            Restart = "always";
            RestartSec = 10;
          };
        };
      }
      // lib.optionalAttrs hasMons {
        # Applies the declared state of the cluster, on the machine that
        # holds the lease.
        apply = {
          description = "Declared state of the Ceph cluster of ${unit}";
          after = ["${unit}.service"] ++ map (secret: secret.restartTarget) applied;
          wants = map (secret: secret.restartTarget) applied;
          restartTriggers = [config.configData."cluster.json".text];
          serviceConfig = {
            ExecStart = "${apply} ${directory}/cluster.json";
            User = runtime;
            RuntimeDirectory = "${runtime}-apply";
            StateDirectory = runtime;
            StateDirectoryMode = "0750";
            SupplementaryGroups = map (secret: secret.group) applied;
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
            Restart = "always";
            RestartSec = 5;
          };
        };
      };
  };
}
