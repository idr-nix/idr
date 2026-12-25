# What the module makes of a configuration, and which ones it refuses.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    machine = name: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              networking.hostName = name;
              system.stateVersion = "26.11";
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf mesh";
                };
              };
            }
          ]
          ++ modules;
      }).config;

    id = "5f5f00000001";
    clientId = "5f5f00000002";
    gatewayId = "5f5f00000003";
    value = text: {exec = "printf %s ${text}";};
    # A secret that the machine has already.
    held = name: {
      path = "/run/test-secrets/${name}";
      group = "root";
      restartTarget = "${name}-restart.target";
      reloadTarget = "${name}-reload.target";
    };
    storage = extra: {
      system.services.storage = {
        imports = [top.self.modules.service.rustfs extra];
        idr.mesh.id = id;
        idr.rustfs = {
          accessKey = "admin";
          secretKey = value "root-secret";
        };
      };
    };
    cluster = {
      idr.mesh.peers.${id}.psk = value "members";
      idr.dataDirs = {
        default.path = "/persist/storage-1";
        drive2.path = "/persist/storage-2";
      };
      idr.rustfs = {
        drives = 2;
        cluster = {
          members = 4;
          rpcSecret = value "rpc-secret";
        };
      };
    };
    single = machine "single" [(storage {})];
    alpha = machine "alpha" [
      (storage {
        imports = [cluster];
        idr.envoy.gateways.public = {
          id = gatewayId;
          psk = value "gateway";
          ingress = {};
        };
        idr.rustfs = {
          port = 19000;
          console.enable = true;
          settings = {
            RUSTFS_REGION = "eu-central-1";
            RUSTFS_ERASURE_SET_DRIVE_COUNT = "4";
            RUSTFS_IAM_MASTER_KEY = held "iam";
            RUSTFS_KMS_VAULT_TOKEN_FILE = held "vault";
            RUSTFS_NOTIFY_WEBHOOK_CLIENT_KEY_PRIMARY = held "webhook";
            RUSTFS_NOTIFY_WEBHOOK_ENDPOINT_PRIMARY = "https://hooks.example.test/caf%C3%A9";
            RUSTFS_CHECK_UPDATE = null;
          };
          buckets.reports = {
            versioning = true;
            configuration.lifecycle.Rule = [
              {
                ID = "expire";
                Status = "Enabled";
                Expiration.Days = 30;
              }
            ];
          };
          buckets."reports-2.archive".objectLock = true;
          policies.reports-read = {
            Version = "2012-10-17";
            Statement = [];
          };
          users.auditor = {
            secretKey = value "auditor";
            policies = ["reports-read"];
          };
          clients.orders = {
            meshId = clientId;
            psk = value "client";
            keys = {
              orders-1 = value "first";
              orders-2 = value "second";
            };
            activeKey = "orders-2";
            policy = {
              Version = "2012-10-17";
              Statement = [];
            };
            policies = ["readonly"];
          };
          gateways.public = {
            s3 = ["s3.example.test"];
            console = ["storage.example.test"];
          };
        };
      })
    ];
    client = machine "client" [
      {
        system.services.orders = {
          imports = [top.self.modules.service.mesh alpha.system.services.storage.idr.rustfs.clients.orders.module];
          idr.mesh.id = clientId;
          process.argv = [(lib.getExe' pkgs.coreutils "true")];
        };
      }
    ];
    wrong = machine "wrong" [
      (storage {
        idr.mesh.instanceName = "fixed";
        idr.rustfs = {
          console = {
            enable = true;
            port = 9000;
          };
          settings.RUSTFS_VOLUMES = "/data";
          cluster = {
            members = 1;
            rpcSecret = value "rpc-secret";
          };
          policies.readonly = {};
          policies.client-orders = {};
          policies."client-orders/" = {};
          policies."readonly,readwrite" = {};
          buckets.reports.configuration.lifecyle = {};
          buckets.app_uploads = {};
          buckets."reports..archive" = {};
          buckets."reports.-archive" = {};
          buckets."reports-.archive" = {};
          buckets."192.168.1.1" = {};
          buckets.locked = {
            objectLock = true;
            versioning = false;
          };
          buckets.replicated = {
            configuration.replication = {};
            versioning = false;
          };
          users.admin = {
            secretKey = value "admin";
            policies = ["missing" "readonly,readwrite"];
          };
          users."bad/key".secretKey = value "invalid";
          users.shared.secretKey = value "shared";
          clients.orders = {
            meshId = id;
            psk = value "client";
            policy = {};
            keys = {
              shared = value "shared";
              spare = value "spare";
            };
          };
          gateways.public = {};
        };
        idr.envoy.gateways.public = {
          id = gatewayId;
          psk = value "gateway";
          ingress = {};
        };
      })
    ];
    lonely = machine "lonely" [
      (storage {
        idr.dataDirs.default.path = "/persist/storage";
        idr.rustfs.settings.RUSTFS_ERASURE_SET_DRIVE_COUNT = 3;
        idr.rustfs.cluster = {
          members = 4;
          rpcSecret = value "rpc-secret";
        };
      })
    ];
    # The client's module in a service of another ID.
    stranger = machine "stranger" [
      {
        system.services.other = {
          imports = [top.self.modules.service.mesh alpha.system.services.storage.idr.rustfs.clients.orders.module];
          idr.mesh.id = "5f5f00000009";
          process.argv = [(lib.getExe' pkgs.coreutils "true")];
        };
      }
    ];
    service = machine: machine.system.services.storage;
    mesh = machine: (service machine).idr.mesh;
    unit = machine: machine.systemd.services.storage;
    declaration = machine: pkgs.writeText "rustfs.json" (service machine).configData."rustfs.json".text;
    failed = machine: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) machine.assertions);
    refuses = machine: message: lib.any (lib.hasInfix message) (failed machine);
    tcp = port: {
      proto = "tcp";
      inherit port;
    };
    ingress = (service alpha).idr.envoy.gateways.public.ingress;
    orders = client.system.services.orders.idr.rustfs-client.orders;
  in {
    checks.rustfs-evaluation = assert failed single == [];
    assert failed alpha == [];
    assert failed client == [];
    assert (mesh single).peers == {} && (mesh single).aliases == null && !(mesh single).rolling.enable;
    assert !lib.any (lib.hasInfix " place ") (unit single).serviceConfig.ExecStartPre;
    assert (mesh alpha).instanceName.generate && (mesh alpha).aliases == "rustfs-pools";
    assert lib.sort lib.lessThan (mesh alpha).shared == ["rustfs-access" "rustfs-applied" "rustfs-pools"];
    assert lib.sort lib.lessThan (mesh single).shared == ["rustfs-access" "rustfs-applied"];
    assert (mesh alpha).leases == ["rustfs-control"] && (mesh alpha).units == ["control"];
    assert (mesh alpha).rolling.enable && (mesh alpha).rolling.maxUnavailable == "100%" && (mesh alpha).rolling.maxConcurrency == 1;
    assert lib.elemAt (mesh alpha).rolling.restartCheck 2 == "restart-check";
    assert (mesh alpha).healthChecks.ready.http.port == 19000;
    assert (mesh alpha).peers.${id}.activeInbound == [(tcp 19000)];
    assert (mesh alpha).peers.${clientId}.activeInbound == [(tcp 19000)];
    assert lib.sort (a: b: a.port < b.port) (mesh alpha).peers.${gatewayId}.activeInbound == [(tcp 9001) (tcp 19000)];
    assert (unit alpha).serviceConfig.DynamicUser && (unit alpha).serviceConfig.StateDirectory == ["storage-1" "storage-2" "storage-targets"];
    assert lib.any (lib.hasPrefix "/run/idr-rustfs:") (unit alpha).serviceConfig.TemporaryFileSystem && lib.any (lib.hasPrefix "/dev/shm:") (unit alpha).serviceConfig.TemporaryFileSystem;
    assert lib.any (argument: lib.hasPrefix "+" argument && lib.hasInfix " place " argument) (unit alpha).serviceConfig.ExecStartPre;
    assert (unit alpha).environment.RUSTFS_ADDRESS == "[::]:19000" && (unit alpha).environment.RUSTFS_CONSOLE_ADDRESS == "[::]:9001";
    assert (unit alpha).environment.RUSTFS_REGION == "eu-central-1" && !((unit alpha).environment ? RUSTFS_CHECK_UPDATE);
    assert !((unit alpha).environment ? RUSTFS_IAM_MASTER_KEY) && !((unit alpha).environment ? RUSTFS_KMS_VAULT_TOKEN_FILE);
    assert (unit alpha).environment.RUSTFS_NOTIFY_WEBHOOK_ENDPOINT_PRIMARY == "https://hooks.example.test/caf%%C3%%A9";
    assert (unit alpha).environment.RUSTFS_TRUSTED_PROXY_EXTRA_NETWORKS == "fd00:1234:5678:5f5f:0000:0003::/96";
    assert (unit single).environment.RUSTFS_CHECK_UPDATE == "false" && (unit single).environment.RUSTFS_CONSOLE_ENABLE == "false";
    assert (service alpha).idr.stateDirectories
    == {
      default = "/var/lib/private/storage-1";
      drive2 = "/var/lib/private/storage-2";
      targets = "/var/lib/private/storage-targets";
    };
    assert lib.any (mount: mount.what == "/persist/storage-2/data") alpha.systemd.mounts;
    assert lib.elem "setting-RUSTFS_IAM_MASTER_KEY:/run/test-secrets/iam" (unit alpha).serviceConfig.LoadCredential;
    assert lib.elem "iam-restart.target" (service alpha).idr.secrets-restarts;
    assert !alpha.systemd.services.storage-control.serviceConfig.DynamicUser;
    # The unit that changes the cluster runs beside a member that starts or
    # waits, with the root key that the members had before.
    assert lib.elem "idr-secrets-for-storage.target" alpha.systemd.services.storage-control.after && !lib.elem "storage.service" alpha.systemd.services.storage-control.after;
    assert lib.any (lib.hasPrefix "previous-secret-key:") alpha.systemd.services.storage-control.serviceConfig.LoadCredential;
    # Each unit restarts for what it reads of the declaration: the member not
    # for the declared buckets, policies and users.
    assert lib.elem (service alpha).configData."rustfs.json".text alpha.systemd.services.storage-control.restartTriggers;
    assert let
      plain = text: builtins.unsafeDiscardStringContext (toString text);
      read = lib.concatMapStrings plain (unit alpha).restartTriggers;
    in
      lib.hasInfix (plain (lib.getExe (service alpha).idr.rustfs.package)) read && !lib.hasInfix "access.json" read;
    assert alpha.systemd.services.storage-control.serviceConfig.ReadWritePaths == ["/var/lib/idr-mesh"];
    assert (service alpha).idr.telemetry.labels.rustfs_cluster == id;
    assert (service alpha).idr.telemetry.metrics.control.file == "/run/storage-control/control.prom";
    assert (service alpha).idr.telemetry.alerts.idr-storage.rules ? IdrRustfsPoolNotServing;
    assert (service alpha).idr.telemetry.dashboards.rustfs.sourceVariable == "source";
    assert !(service alpha).idr.rustfs.otlp.metrics && !(service alpha).idr.rustfs.cluster.rebalance;
    assert ingress.chain.serverNames == ["s3.example.test"] && !ingress.chain.connectionManager.normalize_path;
    # The S3 domains' connections lead to their own routes alone.
    assert ingress.chain.connectionManager.rds.route_config_name == "${id}-s3";
    assert ingress.tlsListeners == ["https"];
    assert orders.endpoint == "http://${id}.mesh:19000" && orders.accessKey == "orders-2" && orders.region == "eu-central-1";
    assert orders.environment.AWS_ACCESS_KEY_ID == "orders-2";
    assert client.system.services.orders.idr.secrets.rustfs-orders.source.exec == "printf %s second";
    assert client.system.services.orders.idr.mesh.peers.${id}.psk.source.exec == "printf %s client";
    assert refuses wrong "variables that the module manages: RUSTFS_VOLUMES";
    assert refuses wrong "distinct ports for the S3 API and the console";
    assert refuses wrong "a pool has two drives or more";
    assert refuses lonely "RUSTFS_ERASURE_SET_DRIVE_COUNT";
    assert refuses wrong "a configuration is one of";
    assert refuses wrong "Invalid names: 192.168.1.1, app_uploads, reports-.archive, reports.-archive, reports..archive";
    assert refuses wrong "cannot suspend versioning on buckets with object lock or replication: locked, replicated";
    assert refuses wrong "neither declared nor RustFS's own: missing";
    assert refuses wrong "needs a generated mesh instance name";
    assert refuses lonely "reach each other with idr.mesh.peers.${id}.psk";
    assert refuses wrong "needs idr.dataDirs.default, each on a filesystem of its own";
    assert refuses wrong "with several of them its activeKey is one of them";
    assert refuses wrong "to more than one user or client: shared";
    assert refuses wrong "duplicates policies generated by clients: client-orders";
    assert refuses wrong "Invalid policies: client-orders/, readonly,readwrite";
    assert refuses wrong "Invalid keys: admin, bad/key";
    assert refuses wrong "cannot replace RustFS's own policies";
    assert refuses wrong "are other services than this one";
    assert refuses wrong "domains for s3 or the console";
    assert refuses stranger "is for the service with the mesh ID ${clientId}";
      pkgs.runCommand "rustfs-evaluation" {nativeBuildInputs = [pkgs.jq];} ''
        jq -e '.cluster == null and .drives == 1 and .secretFiles == {RUSTFS_SECRET_KEY_FILE: "secret-key"} and .secretEnvironment == {}' ${declaration single}
        jq -e '.stateDirectories == ["/var/lib/storage-1", "/var/lib/storage-2"] and .drivesDirectory == "/run/idr-rustfs"' ${declaration alpha}
        jq -e '.hostDrives == ["/var/lib/private/storage-1", "/var/lib/private/storage-2"]' ${declaration alpha}
        jq -e '.cluster.members == 4 and .cluster.registry == "/run/idr-mesh/shared/${id}/rustfs-pools.json" and .drives == 2 and .port == 19000' ${declaration alpha}
        jq -e '.secretEnvironment == {RUSTFS_RPC_SECRET: "rpc-secret", RUSTFS_IAM_MASTER_KEY: "setting-RUSTFS_IAM_MASTER_KEY"}' ${declaration alpha}
        jq -e '.secretFiles.RUSTFS_KMS_VAULT_TOKEN_FILE == "setting-RUSTFS_KMS_VAULT_TOKEN_FILE"' ${declaration alpha}
        jq -e '.secretFiles.RUSTFS_NOTIFY_WEBHOOK_CLIENT_KEY_PRIMARY == "setting-RUSTFS_NOTIFY_WEBHOOK_CLIENT_KEY_PRIMARY"' ${declaration alpha}
        jq -e '.control.region == "eu-central-1" and .control.lease == "/run/idr-mesh/leases/rustfs-control.json"' ${declaration alpha}
        jq -e '.buckets.reports == {objectLock: false, versioning: true, configuration: {lifecycle: {Rule: [{ID: "expire", Status: "Enabled", Expiration: {Days: 30}}]}}}' ${(mesh alpha).declarations.rustfs-access.file}
        jq -e '.users == {auditor: {policies: ["reports-read"]}, "orders-1": {policies: ["client-orders", "readonly"]}, "orders-2": {policies: ["client-orders", "readonly"]}}' ${(mesh alpha).declarations.rustfs-access.file}
        jq -e '.policies | keys == ["client-orders", "reports-read"]' ${(mesh alpha).declarations.rustfs-access.file}
        touch "$out"
      '';
  };
}
