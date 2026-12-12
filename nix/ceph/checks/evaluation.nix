# How idr.ceph becomes Ceph's files and secrets on each machine, and which
# mistakes evaluation refuses. Evaluated only.
{
  top,
  lib,
  system,
}: let
  common = import ./common.nix {
    inherit top lib;
  };
  machine = services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.etcd.main = {
            ipv6Prefix = "fdb4:cb46:0ef1";
            endpoint = "http://localhost:2379";
          };
          system.services = services;
        }
      ];
    })
    .config;
  declaration = common.cluster {
    idr.ceph.settings.osd = {
      osd_max_backfills = 2;
      bluestore_compression_mode = null;
      osd_scrub_auto_repair = true;
    };
    idr.ceph.cluster.rbd.rbd.namespaces.tenant.images.disk.size = "5G";
    idr.ceph.cluster.rgw.users.reports.keys.AKIAEXAMPLE = common.key "s3-secret";
  };
  host = local: machine {ceph = common.service declaration local;};
  monitors = host common.daemons.alpha;
  # A machine with an OSD only.
  storage = host {osd."2".device = "/dev/vdb";};
  json = service: name: builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData.${name}.text);
  conf = service: builtins.unsafeDiscardStringContext service.configData."ceph.conf".text;
  cluster = json monitors.system.services.ceph "cluster.json";
  node = json monitors.system.services.ceph "node.json";
  secrets = config: lib.attrNames config.system.services.ceph.idr.secrets;
  failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
  refuses = changes: text: lib.any (lib.hasInfix text) (failed (machine {ceph = common.service (common.cluster changes) common.daemons.alpha;}).system.services.ceph);
  consumer =
    (machine {
      ceph = common.service declaration common.daemons.alpha;
      app = {config, ...}: {
        imports = [top.self.modules.service.mesh monitors.system.services.ceph.idr.ceph.clients.app.module];
        idr.mesh.id = "a1a1a1a1a1a1";
        idr.ceph-client.app.rbd.maps."rbd/tenant/disk".mount.path = "/mnt/disk";
        process.argv = ["/bin/app"];
      };
    })
    .system
    .services
    .app;
in
  # ceph.conf has the declared sections, without options that are null, and
  # each daemon's keyring.
  assert lib.hasInfix "fsid = ${common.fsid}\n" (conf monitors.system.services.ceph);
  assert lib.hasInfix "mon_initial_members = a,b,c\n" (conf monitors.system.services.ceph);
  assert lib.hasInfix "[osd]\nosd_data = /var/lib/idr-ceph-ceph/osd/$id\nosd_max_backfills = 2\nosd_scrub_auto_repair = true\n" (conf monitors.system.services.ceph);
  assert !(lib.hasInfix "bluestore_compression_mode" (conf monitors.system.services.ceph));
  assert lib.hasInfix "[osd.0]\nkeyring = /run/idr-secrets/svc-ceph--key-osd-0\n" (conf monitors.system.services.ceph);
  # A daemon has Ceph's capabilities, a client its own, and the
  # administrator all.
  assert builtins.match "[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-8[0-9a-f]{3}-[0-9a-f]{12}" cluster.osds."0".uuid != null;
  assert lib.attrNames cluster.osds == ["0" "1" "2"];
  assert cluster.rbd.rbd.images
  == [
    {
      features = [];
      mirroring = null;
      parent = null;
      snapshots = [];
      name = "disk";
      namespace = null;
      size = 134217728;
    }
    {
      features = [];
      mirroring = null;
      parent = null;
      snapshots = [];
      name = "raw";
      namespace = null;
      size = 67108864;
    }
    {
      features = [];
      mirroring = null;
      parent = null;
      snapshots = [];
      name = "disk";
      namespace = "tenant";
      size = 5368709120;
    }
  ];
  assert cluster.pools.data.properties
  == {
    pg_autoscale_mode = "off";
    pg_num = "8";
    size = "2";
  };
  assert cluster.config.global.osd_pool_default_size == "2";
  assert lib.hasInfix ''"osd.0":{"caps":{"mgr":"allow profile osd, allow command 'osd ok-to-stop'","mon":"allow profile osd","osd":"allow *"}'' monitors.system.services.ceph.idr.secrets.auth.source.template;
  assert lib.hasInfix ''"client.admin":{"caps":{"mds":"allow *","mgr":"allow *","mon":"allow *","osd":"allow *"}'' monitors.system.services.ceph.idr.secrets.auth.source.template;
  assert lib.hasInfix ''"rgw":{"reports":{"AKIAEXAMPLE":"$R0"}}'' monitors.system.services.ceph.idr.secrets.auth.source.template;
  # A daemon restarts when its part of the configuration changes, and only
  # then.
  assert let
    other = json (host (lib.recursiveUpdate common.daemons.alpha {osd."0".db = "/dev/vdc";})).system.services.ceph "node.json";
    generation = settings: kind: (lib.findFirst (daemon: daemon.kind == kind) null settings.daemons).generation;
  in
    generation node "osd" != generation other "osd" && generation node "mon" == generation other "mon";
  # A machine reads the keys of its own daemons; one with monitors, all.
  assert secrets storage == ["key-osd-2"];
  assert !(storage.system.services.ceph.configData ? "cluster.json");
  assert lib.elem "auth" (secrets monitors) && lib.elem "mon-keyring" (secrets monitors) && lib.elem "admin-keyring" (secrets monitors);
  assert lib.elem "apply" monitors.system.services.ceph.idr.mesh.units && !(lib.elem "apply" storage.system.services.ceph.idr.mesh.units);
  # A collector reads the metrics of the machine's managers.
  assert let
    metrics = changes: local: lib.mapAttrs (_: declared: {inherit (declared.tcp) address port;}) (machine {ceph = common.service (common.cluster (lib.recursiveUpdate {idr.ceph.cluster.mgr.modules = ["prometheus"];} changes)) local;}).system.services.ceph.idr.telemetry.metrics;
  in
    monitors.system.services.ceph.idr.telemetry.metrics
    == {}
    && metrics {} common.daemons.alpha
    == {
      mgr = {
        address = "::1";
        port = 9283;
      };
    }
    && metrics {} common.daemons.gamma == {}
    && metrics {
      idr.ceph.cluster.config.mgr = {
        "mgr/prometheus/server_addr" = "0.0.0.0";
        "mgr/prometheus/server_port" = 9284;
      };
    }
    common.daemons.alpha
    == {
      mgr = {
        address = "127.0.0.1";
        port = 9284;
      };
    };
  # The cluster's machines peer with each other and with each client.
  assert lib.attrNames monitors.system.services.ceph.idr.mesh.peers == ["a1a1a1a1a1a1" common.meshId];
  # A client has the cluster's general and client sections, and its keyring.
  assert let
    text = builtins.unsafeDiscardStringContext consumer.configData."ceph-app.conf".text;
  in
    lib.hasInfix "fsid = ${common.fsid}\n" text && lib.hasInfix "[client.app]\nkeyring = /run/idr-secrets/svc-app--ceph-app\n" text && !(lib.hasInfix "[osd]" text);
  assert lib.attrNames consumer.idr.mesh.peers == [common.meshId];
  # Mistakes.
  assert failed monitors.system.services.ceph == [];
  assert refuses {idr.ceph.settings.global.fsid = "main";} "must be the cluster's UUID";
  assert lib.any (lib.hasInfix "needs its key") (failed (machine {ceph = common.service declaration {mgr.z = {};};}).system.services.ceph);
  assert refuses {idr.ceph.settings.global.debug_ms = "1\n[osd]";} "single lines";
  assert refuses {idr.ceph.secretSettings.global.rgw_sts_key.secret = common.key "s3-secret";} "only clients read"; true
