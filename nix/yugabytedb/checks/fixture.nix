# YugabyteDB's checks build on the mesh fixture: alpha runs etcd and the
# nodes db-1, db-2 and db-3 of one cluster, as three services, each with a
# master and a generated name. Beta runs the applications.
{
  top,
  placement ? false,
}: {
  config,
  lib,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  ids = {
    db = "55aa55aa55aa";
    shop = "66aa66aa66aa";
    events = "77aa77aa77aa";
    audit = "88aa88aa88aa";
  };
  psk = {exec = "printf %s ${meshFixture.psk}";};
  names = ["db-1" "db-2" "db-3"];
  zones = {
    db-1 = "a";
    db-2 = "b";
    db-3 = "c";
  };
  package = pkgs.callPackage ../package.nix {};
  database = node: {
    imports = [top.self.modules.service.yugabytedb];
    idr.mesh = {
      id = ids.db;
      peers.${ids.db}.psk = psk;
      # The test's timing: a node's readiness shows within seconds, and a
      # check that fails at once takes it out after about as long as by
      # default, as while the masters elect a leader.
      rolling.drainSeconds = 2;
      healthChecks = lib.genAttrs ["tserver" "ysql" "ycql" "master"] (_: {
        intervalSeconds = 2;
        successThreshold = 1;
        failureThreshold = 8;
      });
    };
    idr.yugabytedb = {
      inherit package;
      masters = 3;
      location = lib.mkIf placement "lab.eu.${zones.${node}}";
      placement = lib.mkIf placement "lab.eu.a,lab.eu.b,lab.eu.c";
      clients.shop = {
        meshId = ids.shop;
        inherit psk;
      };
      # Three nodes in one machine of the test.
      settings = lib.genAttrs ["master" "tserver"] (kind:
        {
          memory_limit_hard_bytes = 1073741824;
          num_reactor_threads = 2;
          ysql_num_shards_per_tserver = 1;
          yb_num_shards_per_tserver = 1;
        }
        // lib.optionalAttrs (kind == "master") {
          transaction_table_num_tablets = 3;
          # The cluster's creation writes hundreds of catalog entries, each
          # synced to the test machine's slow disk otherwise.
          durable_wal_write = false;
        });
    };
    systemd.service.wantedBy = lib.mkOverride 900 [];
  };
  # An application: a service of the mesh that runs `argv`.
  application = id: modules: argv: {
    imports = [top.self.modules.service.mesh] ++ modules;
    idr.mesh.id = id;
    process.argv = argv;
    systemd.service = {
      wantedBy = lib.mkOverride 900 [];
      serviceConfig.DynamicUser = true;
    };
  };
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
  _module.args.yugabytedbFixture = {
    inherit ids psk names package database application;
    script = ''
      dbs = ${builtins.toJSON names}
      ysqlsh = "${package}/bin/ysqlsh -X -A -t -v ON_ERROR_STOP=1"

      def start_cluster():
          setup_mesh()
          alpha.succeed("systemctl start --no-block " + " ".join(dbs))
          for db in dbs:
              alpha.wait_for_unit(f"{db}.service", timeout=600)
              wait_ready(alpha, db)
              alpha.wait_until_succeeds(f"test $(systemctl show {db}-reconcile -P SubState) = exited", timeout=300)

      # The environment that an application's main unit has.
      def environment(service):
          return beta.succeed(f"systemctl show --property=Environment --value {service}.service").strip()

      # YSQL in an application's network, as the module's environment says.
      def sql(service, statement, options=""):
          return inside(f"env {environment(service)} {options} {ysqlsh} -c \"{statement}\"", service)

      def ready(db):
          return json.loads(alpha.succeed("idr-mesh status"))["workloads"][db]["ready"]

      # An active node can still wait for its cluster.
      def wait_ready(machine, db):
          machine.wait_until_succeeds(f"idr-mesh status | jq -e '.workloads[\"{db}\"].ready'", timeout=300)
    '';
  };

  globalTimeout = 20 * 60;
  nodes.alpha = {
    # Forwarding the three nodes' catalog logs to the emulated serial
    # port stalls the VM past the probe deadlines. Keep the full journal.
    services.journald.settings.Journal.MaxLevelConsole = lib.mkForce "warning";
    virtualisation = {
      memorySize = lib.mkForce 12288;
      cores = lib.mkForce 6;
    };
    environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-yugabytedb];
    system.services = lib.genAttrs names database;
  };
  nodes.beta.environment.systemPackages = [package];
}
