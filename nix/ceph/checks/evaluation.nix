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
  automatic = machine {
    ceph = common.service (common.cluster {idr.ceph.cluster.auth."client.bootstrap-osd".key = common.key "osd-3";}) {
      autoOsd.data.device = "/dev/vdb";
      autoOsd.extra.device = "/dev/vdc";
    };
  };
  controlNode = local:
    machine {
      ceph = common.service (common.cluster {idr.ceph.cluster.auth."mgr.c".key = common.key "mgr-c";}) ({autoControl = true;} // local);
    };
  control = controlNode {autoMds = ["a"];};
  json = service: name: builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData.${name}.text);
  conf = service: builtins.unsafeDiscardStringContext service.configData."ceph.conf".text;
  cluster = json monitors.system.services.ceph "cluster.json";
  node = json monitors.system.services.ceph "node.json";
  secrets = config: lib.attrNames config.system.services.ceph.idr.secrets;
  failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
  refuses = changes: text: lib.any (lib.hasInfix text) (failed (machine {ceph = common.service (common.cluster changes) common.daemons.alpha;}).system.services.ceph);
  appWith = settings:
    (machine {
      ceph = common.service declaration common.daemons.alpha;
      app = {
        imports = [top.self.modules.service.mesh monitors.system.services.ceph.idr.ceph.clients.app.module settings];
        idr.mesh.id = "a1a1a1a1a1a1";
        idr.ceph-client.app.rbd.maps."rbd/tenant/disk".mount.path = "/mnt/disk/";
        process.argv = ["/bin/app"];
      };
    })
    .system
    .services
    .app;
  consumer = appWith {};
  rgwExport = key:
    appWith {
      imports = [top.self.modules.service.ceph-nfs];
      idr.ceph-nfs = {
        user = "ganesha";
        group = "exports";
        client = "app";
        settings.EXPORT.FSAL = {
          Name = "RGW";
          Access_Key_Id = "AKIAEXAMPLE";
          secret_access_key = key;
        };
      };
    };
  perInstance = {idr.ceph-client.app.rbd.maps."rbd/tenant/disk".perInstanceSize = "1G";};
  gateway = {
    settings ? {},
    overrides ? {},
  }: let
    storage = common.cluster {
      idr.ceph = {
        inherit settings;
        cluster.rgw = {
          endpoint = "http://b2b2b2b2b2b2.mesh";
          users."acme$writer".keys.AKIAWRITER = common.key "tenant-one";
          users."acme$reader".keys.AKIAEXAMPLE = common.key "s3-secret" // {generate.random = {};};
          users."other$reader".keys.AKIAOTHER = common.key "tenant-two";
          buckets.orders.owner = "acme$writer";
        };
        clients.rgw = {
          entity = "client.rgw.a";
          meshId = "b2b2b2b2b2b2";
          psk = common.key "client-psk";
          key = common.key "rgw-a";
          caps.mon = "allow rw";
        };
      };
    };
  in
    machine {
      rgw = {
        imports = [
          top.self.modules.service.mesh
          top.self.modules.service.ceph-rgw
          (machine {ceph = common.service storage common.daemons.alpha;}).system.services.ceph.idr.ceph.clients.rgw.module
          overrides
        ];
        idr.mesh.id = "b2b2b2b2b2b2";
        idr.ceph-rgw.client = "rgw";
      };
    };
in
  assert consumer.idr.mountProviders."/mnt/disk".unit == "ceph-app-attach";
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
  assert secrets automatic == ["key-client-bootstrap-osd"];
  assert !(lib.elem "control" automatic.system.services.ceph.idr.mesh.shared);
  assert control.system.services.ceph.idr.mesh.instanceName.generate;
  assert (failed control.system.services.ceph) == [];
  assert lib.elem "control" control.system.services.ceph.idr.mesh.shared;
  assert lib.all (name: lib.elem name (secrets control)) ["admin-keyring" "mon-keyring" "key-mgr-a" "key-mgr-b" "key-mgr-c" "key-mds-a"];
  assert let
    rejects = local: message: lib.any (lib.hasInfix message) (failed (controlNode local).system.services.ceph);
  in
    rejects {
      autoControl = false;
      autoMds = ["a"];
    } "autoMds"
    && rejects {autoMds = ["a" "a"];} "autoMds"
    && rejects {autoMds = ["d"];} "autoMds"
    && rejects {
      autoMds = ["a"];
      mds.a = {};
    } "autoMds"
    && rejects {autoMds = ["b"];} "needs its key";
  assert refuses {
    idr.ceph.daemons.autoControl = true;
    idr.ceph.cluster.auth."mgr.c".key = common.key "mgr-c";
  } "no explicit";
  assert lib.any (lib.hasInfix "autoControl") (failed (host {autoControl = true;}).system.services.ceph);
  assert automatic.system.services.ceph.idr.stateDirectories.default == "/var/lib/private/idr-ceph-ceph";
  assert automatic.system.services.ceph.idr.mesh.instanceName.generate;
  assert (failed automatic.system.services.ceph) == [];
  assert refuses {idr.ceph.daemons.autoOsd.data.device = "/dev/vdc";} "client.bootstrap-osd";
  assert refuses {
    idr.ceph.cluster.auth."client.bootstrap-osd".key = common.key "osd-3";
    idr.ceph.daemons.autoOsd.data.device = "/dev/vdb";
  } "devices of its own";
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
  assert consumer.idr.mesh.peers.${common.meshId}.dependency;
  assert !(appWith {idr.mesh.peers.${common.meshId}.dependency = false;}).idr.mesh.peers.${common.meshId}.dependency;
  assert !(builtins.tryEval (rgwExport "literal").configData."ganesha.conf".text).success;
  assert let
    server = rgwExport (common.key "s3-secret");
    key = server.idr.ceph-nfs.settings.EXPORT.FSAL.secret_access_key;
  in
    lib.elem key server.idr.secrets-used
    && lib.elem key.restartTarget server.idr.secrets-restarts
    && lib.hasInfix "AKIAEXAMPLE" server.configData."ganesha.conf".text;
  # A gateway serves HTTP on port 80 unless a section that it reads has other
  # frontends, and shares no runtime directory with a client of its name.
  assert let
    default = gateway {};
    directory = unit: default.systemd.services.${unit}.serviceConfig.RuntimeDirectory;
  in
    default.system.services.rgw.idr.ceph-rgw.port
    == 80
    && default.system.services.rgw.idr.mesh.peers.${common.meshId}.dependency
    && directory "rgw" != directory "rgw-ceph-rgw";
  assert !(gateway {overrides.idr.mesh.peers.${common.meshId}.dependency = false;}).system.services.rgw.idr.mesh.peers.${common.meshId}.dependency;
  assert lib.all (settings: let
    served = (gateway {inherit settings;}).system.services.rgw;
  in
    served.idr.ceph-rgw.port == 443 && !(lib.hasInfix "endpoint=[::]:80" served.configData."ceph-rgw.conf".text)) [
    {
      client."rgw frontends" = ["beast ssl_endpoint=[::]:443" "beast ssl_port=8443"];
      global.rgw_frontends = "beast port=8080";
    }
    {global.rgw_frontends = "\"beast ssl_endpoint=[::]:443\"";}
  ];
  assert let
    grant = {
      meshId = "f6f6f6f6f6f6";
      psk = common.key "client-psk";
      bucket = "orders";
      user = "acme$reader";
      accessKey = "AKIAEXAMPLE";
    };
    gatewayService = clients:
      (gateway {
        settings.global.rgw_frontends = "beast ssl_port=8443";
        overrides.idr.ceph-rgw.clients = clients;
      }).system.services.rgw;
    server = gatewayService {reader = grant;};
    application = machine {
      reader = {
        imports = [top.self.modules.service.mesh server.idr.ceph-rgw.clients.reader.module];
        process.argv = ["/bin/reader"];
      };
    };
    reader = application.system.services.reader;
    s3 = reader.idr.ceph-rgw-client.reader;
    rejected = change: lib.any (lib.hasInfix "clients.reader") (failed (gatewayService {reader = grant // change;}));
  in
    !((gatewayService {}).idr.mesh.peers ? ${grant.meshId})
    && failed server == []
    && map (block: block.secret.rotationKey.key) server.idr.secrets-rotation-blocked == ["s3-secret"]
    && server.idr.mesh.peers.${grant.meshId}.inbound.rgw.port == 8443
    && reader.idr.mesh.id == grant.meshId
    && reader.idr.mesh.peers.b2b2b2b2b2b2.psk.source.key == "client-psk"
    && s3.endpoint == "https://b2b2b2b2b2b2.mesh:8443"
    && s3.bucket == grant.bucket
    && s3.accessKey == grant.accessKey
    && s3.secretKey.source.key == "s3-secret"
    && lib.hasInfix "svc-reader--" (toString s3.secretKey.path)
    && lib.elem s3.secretKey.group application.systemd.services.reader.serviceConfig.SupplementaryGroups
    && lib.elem s3.secretKey.restartTarget reader.idr.secrets-restarts
    && lib.all (secret: secret.source.key or null != "s3-secret") server.idr.secrets-used
    && lib.all rejected [
      {bucket = "missing";}
      {user = "other";}
      {accessKey = "UNKNOWN";}
      {
        user = "other$reader";
        accessKey = "AKIAOTHER";
      }
    ];
  assert consumer.idr.mesh.instanceName == null;
  assert (appWith perInstance).idr.mesh.instanceName.generate;
  assert let
    meshFor = settings: (appWith (lib.recursiveUpdate perInstance settings)).idr.mesh;
    generated = meshFor {};
    data = meshFor {idr.dataDirs.default.path = "/srv/app";};
    custom = meshFor {
      idr.mesh.instanceName = {
        generate = true;
        path = "/private/name.json";
      };
    };
    fixed = meshFor {
      idr.mesh.instanceName = "replica";
      idr.dataDirs.default.path = "/srv/app";
    };
  in
    generated.instanceName.path
    == "/var/lib/idr-mesh-names/app.json"
    && data.instanceName.path == "/srv/app/instance-name.json"
    && custom.instanceName.path == "/private/name.json"
    && lib.all (mesh: mesh.instanceStatePrefix == mesh.instanceName.path) [generated data custom]
    && fixed.instanceStatePrefix == generated.instanceName.path;
  assert failed (appWith perInstance) == [];
  assert let
    refused = settings: lib.any (lib.hasInfix "perInstanceSize") (failed (appWith (lib.recursiveUpdate perInstance settings)));
  in
    refused {idr.mesh.instanceName = null;}
    && refused {
      idr.mesh.instanceName = {
        generate = true;
        path = "/mnt/disk/instance.json";
      };
    }
    && refused {idr.ceph-client.app.rbd.maps."rbd/copy@base".perInstanceSize = "1G";};
  # Another cluster's secret may have the name of one of this machine's. An
  # option that does not expect a foreign secret refuses the clash.
  assert let
    named = name: {idr.secrets.shared = common.key name;};
    theirs = (machine {ceph = named "client-other";}).system.services.ceph.idr.secrets.shared;
    ours = changes: let
      config = machine {
        ceph.imports = [(common.service (common.cluster changes) common.daemons.alpha) (named "client-psk")];
      };
    in {
      peer = config.system.services.ceph.idr.ceph.peers.site-b;
      refused = lib.any (lib.hasInfix "different secrets: svc-ceph--shared.") (failed config);
    };
    expected = ours {
      idr.ceph.peers.site-b = {
        meshId = "d0d0d0d0d0d0";
        inherit (common) fsid;
        mons = ["x"];
        psk = theirs;
        entity = "client.other";
        key = theirs;
      };
    };
  in
    !expected.refused
    && lib.all (secret: secret.path != theirs.path && secret.source.key == "client-other") [expected.peer.psk expected.peer.key]
    && (ours {idr.secrets-used = [theirs];}).refused;
  # Mistakes.
  assert failed monitors.system.services.ceph == [];
  assert refuses {idr.ceph.settings.global.fsid = "main";} "must be the cluster's UUID";
  assert lib.any (lib.hasInfix "needs its key") (failed (machine {ceph = common.service declaration {mgr.z = {};};}).system.services.ceph);
  assert refuses {idr.ceph.settings.global.debug_ms = "1\n[osd]";} "single lines";
  assert refuses {idr.ceph.secretSettings.global.rgw_sts_key.secret = common.key "s3-secret";} "only clients read"; true
