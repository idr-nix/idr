# RustFS's checks build on the mesh fixture: alpha runs etcd, and every
# machine has two instances of one cluster, each on a disk of its own, of
# which a check starts those it needs. The application `shop` on gamma is a
# client. Every secret is a fixed test value that protects only test data.
{top}: {
  lib,
  config,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  inherit (pkgs.stdenv.hostPlatform) system;
  id = "5f5f00000001";
  shopId = "5f5f00000002";
  # A secret source that another machine can provide too.
  value = text: {
    exec = "printf %s ${lib.escapeShellArg text}";
    secrets = {};
  };
  accessKey = "public-test-root";
  secretKey = "public-test-root-secret";
  # A member of the cluster, by its unit's name, on the disk of that name.
  member = name: {
    imports = [top.self.modules.service.rustfs];
    idr.mesh.id = id;
    idr.mesh.peers.${id}.psk = value meshFixture.psk;
    idr.dataDirs.default = {
      path = "/srv/${name}";
      requiredMount = true;
    };
    idr.rustfs = {
      inherit accessKey;
      secretKey = lib.mkDefault (value secretKey);
      cluster = {
        members = 3;
        rpcSecret = value "public-test-rpc-secret";
      };
      buckets.reports.versioning = true;
      clients.shop = {
        meshId = shopId;
        psk = value meshFixture.psk;
        keys = lib.mkDefault {shop-1 = value "public-test-shop-1";};
        policy = {
          Version = "2012-10-17";
          Statement = [
            {
              Effect = "Allow";
              Action = ["s3:GetObject" "s3:PutObject" "s3:DeleteObject" "s3:ListBucket"];
              Resource = ["arn:aws:s3:::reports" "arn:aws:s3:::reports/*"];
            }
          ];
        };
      };
    };
    systemd.service.wantedBy = lib.mkOverride 900 [];
  };
  disks = ["first" "second"];
in {
  imports = [
    (lib.modules.importApply ../../mesh/checks/fixture.nix {
      inherit top;
      gamma = true;
    })
  ];
  _module.args.rustfsFixture = {
    inherit id shopId value member accessKey secretKey;
    script = ''
      import json
      from concurrent.futures import ThreadPoolExecutor

      members = [alpha, beta, gamma]

      # The cluster's places as the mesh stores them; none before the first
      # member asked for one.
      def pools(machine, service="first"):
          status, stored = machine.execute(f"cat /var/lib/idr-mesh/shared/{service}/*/values/${id}/rustfs-pools.json")
          return json.loads(stored)["value"] if status == 0 else {"pools": [], "pending": [], "aliases": {}}

      def rc(machine, arguments, service="first"):
          return machine.succeed(f"idr-rustfs-cli {service} rc {arguments}")

      def pids(service="first"):
          return {machine.name: machine.succeed(f"systemctl show {service}.service --property=MainPID --value").strip() for machine in members}

      # Pass only arguments and standard streams to the shop on gamma.
      def shop(arguments):
          return f"${pkgs.s6}/bin/s6-sudo -e /run/shop/s3 {arguments}"

      # The members have made a key of the shop once RustFS tells of it and
      # of its policy.
      def await_key(name):
          alpha.wait_until_succeeds(f"idr-rustfs-cli first rc admin user info rustfs {name} --json | jq -e '.policies == [\"client-shop\"]'", timeout=90)

      # A write of the shop to every member, as its name leads to all of
      # them. The others learn of a key and its policy a moment after the
      # member that made them.
      def write(name, content):
          gamma.wait_until_succeeds(f"for i in $(seq 6); do echo {content} | " + shop(f"pipe s3://reports/{name}") + " || exit 1; done", timeout=20)

      def deploy(machine, generation):
          machine.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=300)

      # Steps on different machines, at once.
      def together(*steps):
          with ThreadPoolExecutor(max_workers=len(steps)) as executor:
              for future in [executor.submit(step) for step in steps]:
                  future.result()

      # The member whose control unit holds the lease, once one does.
      def holder(service="first"):
          found = []
          def one(_):
              found[:] = [machine for machine in members if "idr_rustfs_control_lease 1" in machine.execute(f"cat /run/{service}-control/control.prom")[1]]
              return len(found) == 1
          retry(one, timeout_seconds=60)
          return found[0]

      def counted(machine, metric, service="first"):
          return float(machine.succeed(f"grep '^{metric} ' /run/{service}-control/control.prom").split()[1])
    '';
  };

  defaults = {
    specialisation = let
      shop = activeKey: {
        idr.rustfs.clients.shop = {
          keys = {
            shop-1 = value "public-test-shop-1";
            shop-2 = value "public-test-shop-2";
          };
          inherit activeKey;
        };
      };
      generation = configuration: {configuration.system.services = lib.genAttrs disks (_: configuration);};
    in {
      # The members get a second key for the shop,
      added = generation (shop "shop-1");
      # the shop moves to it,
      keys = generation (shop "shop-2");
      # and the first key goes, while the root user gets another secret key.
      rotated = generation {
        idr.rustfs = {
          clients.shop.keys = {shop-2 = value "public-test-shop-2";};
          secretKey = value "public-test-root-secret-2";
        };
      };
    };
    environment.systemPackages = [top.self.packages.${system}.idr-rustfs-cli pkgs.jq pkgs.util-linux];
    system.services = lib.genAttrs disks member;
    virtualisation = {
      memorySize = lib.mkForce 3072;
      # Each member's drive is a filesystem of its own, as RustFS expects of
      # a drive that it fills again.
      emptyDiskImages = map (_: 1024) disks;
      fileSystems = lib.listToAttrs (lib.imap0 (index: name:
        lib.nameValuePair "/srv/${name}" {
          device = "/dev/vd${builtins.elemAt ["b" "c" "d" "e"] index}";
          fsType = "ext4";
          autoFormat = true;
        })
      disks);
    };
  };

  # The collector's module, with which the members turn their telemetry on
  # and whose machine checks the alerts while it is built.
  nodes.alpha = {
    imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
    system.services.first.idr.telemetry.alerts.idr-first.tests = let
      series = name: labels: values: {
        series = "${name}{${lib.concatStringsSep ", " (lib.mapAttrsToList (label: value: "${label}=${builtins.toJSON value}") ({
            rustfs_cluster = id;
            source = "first";
          }
          // labels))}}";
        inherit values;
      };
      fires = at: name: summary: {
        eval_time = at;
        alertname = name;
        exp_alerts = lib.optional (summary != null) {
          exp_labels.rustfs_cluster = id;
          exp_annotations = {inherit summary;};
        };
      };
    in [
      {
        interval = "1m";
        input_series = [
          # One member loses the write quorum after ten minutes.
          (series "idr_rustfs_write_quorum" {machine = "m1";} "1x40")
          (series "idr_rustfs_write_quorum" {machine = "m2";} "1x10 0x30")
          # A pool joins after five minutes and is not taken up.
          (series "idr_rustfs_pools" {
            machine = "m1";
            state = "joining";
          } "0x5 1x35")
          # Its take-up begins after 20 minutes and does not end.
          (series "idr_rustfs_pools" {
            machine = "m1";
            state = "committing";
          } "0x20 1x20")
          # The declarations were applied last at the start.
          (series "idr_rustfs_access_applied_time_seconds" {machine = "m1";} "0x40")
        ];
        alert_rule_test = [
          (fires "12m" "IdrRustfsWriteQuorumLost" null)
          (fires "14m" "IdrRustfsWriteQuorumLost" "A member of RustFS ${id} cannot write to every set of drives: too many members or drives of a set are gone.")
          (fires "30m" "IdrRustfsPoolNotServing" null)
          (fires "37m" "IdrRustfsPoolNotServing" "A pool of RustFS ${id} has not been taken up for 30 minutes: a member of the cluster does not serve, or the pool's members are not ready.")
          (fires "25m" "IdrRustfsPoolTakeUpUnfinished" null)
          (fires "27m" "IdrRustfsPoolTakeUpUnfinished" "RustFS ${id} has not finished taking up a pool for 5 minutes, and refuses writes until every member has: start the member that is down, or retire its place for a new one.")
          (fires "18m" "IdrRustfsAccessNotApplied" null)
          (fires "25m" "IdrRustfsAccessNotApplied" "No member of RustFS ${id} has found or made the declared buckets, policies and users in place for 15 minutes: steps fail, or the member that holds the lease has another declaration than the newest.")
        ];
      }
    ];
  };

  nodes.gamma = nixos: {
    system.services.shop = {config, ...}: let
      s3 = config.idr.rustfs-client.shop;
    in {
      # From the machine's own member, so that the shop follows its
      # deployments.
      imports = [nixos.config.system.services.first.idr.rustfs.clients.shop.module];
      idr.mesh.id = shopId;
      process.argv = [
        (pkgs.writers.writeNu "shop" ''
          $env.AWS_SECRET_ACCESS_KEY = (open --raw $env.AWS_SECRET_KEY_FILE | str trim)
          $env.AWS_ACCESS_KEY_ID | save --force /run/shop/access-key
          exec ${pkgs.s6}/bin/s6-ipcserver -a 0700 /run/shop/s3 ${pkgs.s6}/bin/s6-sudod ${lib.getExe pkgs.s5cmd} --endpoint-url $env.AWS_ENDPOINT_URL
        '')
      ];
      systemd.service = {
        environment = s3.environment // {AWS_SECRET_KEY_FILE = toString s3.secretKey.path;};
        serviceConfig.DynamicUser = true;
        serviceConfig.RuntimeDirectory = "shop";
        wantedBy = lib.mkOverride 900 [];
      };
    };
  };
}
