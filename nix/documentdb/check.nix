top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.documentdb-postgresql = pkgs.testers.runNixOSTest ({
      nodes,
      meshFixture,
      postgresqlFixture,
      ...
    }: let
      inherit (postgresqlFixture) orders psk client value;
    in {
      name = "documentdb-postgresql";
      imports = [(lib.modules.importApply ../postgresql/checks/fixture.nix {inherit top;})];
      defaults.system.services.orders = {
        imports = [orders top.self.modules.service.documentdb];
        idr.mesh.tls.caSecret = value "public-test-passphrase";
        idr.documentdb = {
          backend = "postgresql";
          clients.messages = {
            meshId = "777777777777";
            inherit psk;
            access = "readWriteAnyDatabase";
            password = value "Example_Test12345!";
          };
        };
        idr.postgresql.databases.postgres.sql = "SELECT documentdb_api.create_collection('messages','events');";
      };
      nodes.alpha = {config, ...}: {
        idr.etcd.clusters.main.rbac = config.system.services.orders.idr.postgresql.etcd.rbac;
        system.services.reader = {
          imports = [client nodes.beta.system.services.orders.idr.documentdb.clients.messages.module];
          idr.mesh.id = "777777777777";
        };
      };
      testScript =
        meshFixture.script
        + postgresqlFixture.script
        + ''
          start_all()
          alpha.wait_for_unit("reader.service")
          for machine in members.values():
              machine.wait_for_unit("orders.service")
              shared = patroni(machine, "/config")["postgresql"]["parameters"]
              assert "cron.host" not in shared and "documentdb.localhost_connection_string" not in shared
              socket = query(machine, "SHOW unix_socket_directories")
              assert query(machine, "SHOW cron.use_background_workers") == "on"
              assert query(machine, "SHOW documentdb.localhost_connection_string") == "host=" + socket
          url="${nodes.alpha.system.services.reader.idr.documentdb-client.messages.url}"
          def mongo_query(statement):
              return inside("${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"} '" + url + "' -u messages -p 'Example_Test12345!' --quiet --eval '" + statement + "'", "reader")
          alpha.wait_until_succeeds(mongo_query("db.events.insertOne({x:1})"), timeout=120)
          alpha.succeed(inside("${import ../mongodb/driver pkgs.pkgsLinux} '" + url + "' messages ${nodes.alpha.system.services.reader.idr.documentdb-client.messages.password.path} events", "reader"))
          names = {m: json.loads(m.succeed("cat /var/lib/idr-mesh-names/orders.json"))["state"] for m in members.values()}
          status = inside("curl -fsS --noproxy '*' http://[::1]:8008/primary", "orders")
          standby = inside("curl -fsS --noproxy '*' http://[::1]:8008/synchronous", "orders")
          leader = next(m for m in members.values() if m.execute(status)[0] == 0)
          target = next(m for m in members.values() if m != leader)
          def scheduled(machine):
              latest = query(machine, "SELECT coalesce(max(runid),0) FROM cron.job_run_details")
              retry(lambda _: query(machine, f"SELECT count(DISTINCT jobid) FROM cron.job_run_details JOIN cron.job USING (jobid) WHERE runid > {latest} AND jobname LIKE 'documentdb_index_build_task_%' AND status = 'succeeded'") == "2", timeout_seconds=30)
          scheduled(leader)
          target.wait_until_succeeds(standby)
          alpha.succeed(f"idr-postgresql orders patronictl switchover 666666666666 --candidate {names[target]} --force")
          target.wait_until_succeeds(status)
          scheduled(target)
          leader.wait_until_succeeds(standby, timeout=60)
          alpha.wait_until_succeeds(mongo_query("if(!db.events.findOne({x:1})) quit(1); db.events.insertOne({x:2})"), timeout=60)
        '';
    });
  };
}
