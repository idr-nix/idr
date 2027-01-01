top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mongodb-cluster = pkgs.testers.runNixOSTest ({
      meshFixture,
      config,
      ...
    }: let
      value = text: {
        exec = "printf %s ${lib.escapeShellArg text}";
        secrets = {};
      };
      psk = value meshFixture.psk;
      collector = lib.modules.importApply ../telemetry/checks/collector.nix {inherit top;};
      promql = import ../telemetry/checks/promql.nix {inherit lib;};
      collected = node: node.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.history;
      monitored = collected config.nodes.beta;
      cluster = "${meshFixture.prefix}:6666:6666:6666";
      server = {config, ...}: {
        idr.secrets.storage = value "public-test-secret";
        imports = [top.self.modules.service.mongodb];
        idr.mesh.id = "666666666666";
        idr.mesh.peers."666666666666".psk = psk;
        idr.mesh.peers."888888888888".psk = psk;
        idr.mongodb = {
          exporter.password = value "metrics-test";
          backup = {
            password = value "backup-test";
            schedule = "yearly";
            settings.storage = {
              type = "s3";
              s3 = {
                region = "us-east-1";
                endpointUrl = "http://888888888888.mesh:7070";
                bucket = "snapshots";
                forcePathStyle = true;
                credentials = {
                  access-key-id = "public-test-access";
                  secret-access-key = config.idr.secrets.storage;
                };
              };
            };
          };
          settings.replication.replSetName = "history";
          memberSettings.alpha.arbiterOnly = true;
          memberKeys = [(value "SampleClusterKey")];
          adminPassword = value "test-admin";
          clients.history = {
            inherit psk;
            meshId = "555555555555";
            password = value "test-pass";
            roles = [
              {
                role = "readWrite";
                db = "history";
              }
            ];
          };
        };
      };
    in {
      name = "mongodb-cluster";
      imports = [
        (lib.modules.importApply ../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      defaults = {
        system.services.history = server;
        environment.systemPackages = [top.self.packages.${pkgs.pkgsLinux.stdenv.hostPlatform.system}.idr-mongodb];
        virtualisation.memorySize = lib.mkForce 3072;
      };
      nodes.beta.imports = [collector];
      nodes.beta.system.services.history.imports = [(lib.modules.importApply ./alert-tests.nix {inherit top;})];
      nodes.gamma = {extendModules, ...}: {
        imports = [collector];
        # Evaluated only: what the same member declares without a collector.
        system.build.unobserved =
          (extendModules {
            modules = [{system.services.telemetry-collector.idr.telemetry.collector.enable = lib.mkForce false;}];
          }).config.system.services.history.idr.telemetry;
      };
      nodes.beta.system.services.repository = lib.modules.importApply ../testing/s3.nix {
        inherit top psk;
        meshId = "888888888888";
        clients = ["666666666666"];
        buckets = ["snapshots"];
      };
      nodes.alpha.imports = [collector];
      nodes.alpha.system.switch.enable = true;
      # The first member to register cannot be elected.
      nodes.alpha.system.services.history.idr.mesh.instanceName = "alpha";
      nodes.alpha.system.services.reader = client @ {...}: {
        imports = [config.nodes.beta.system.services.history.idr.mongodb.clients.history.module];
        idr.mesh.id = "555555555555";
        process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
        systemd.service.environment.MONGO_URL = client.config.idr.mongodb-client.history.url;
      };
      testScript = assert promql.tested "history" config.nodes.beta.system.services.history monitored.alerts;
      # The delayed group comes from alert-tests.nix.
      assert lib.attrNames monitored.alerts == ["idr-mongodb" "idr-mongodb-backup-${lib.replaceStrings [":"] ["-"] cluster}" "idr-mongodb-delayed-3600" "idr-mongodb-replica-set"];
      # A ruler takes a group only if every member declares it alike.
      assert (collected config.nodes.gamma).alerts == removeAttrs monitored.alerts ["idr-mongodb-delayed-3600"];
      # An arbiter has neither an exporter nor backups.
      assert (collected config.nodes.alpha).alerts == {} && (collected config.nodes.alpha).files == null;
      assert let
        inherit (config.nodes.gamma.system.build) unobserved;
      in
        !unobserved.collecting && unobserved.alerts == {} && lib.attrNames unobserved.metrics == ["mongodb"];
      # Monitoring backups does not let the exporter read PBM's credentials in admin.
      assert config.nodes.beta.system.services.history.idr.mongodb.users.idr-monitor.roles
      == [
        "clusterMonitor"
        {
          role = "read";
          db = "local";
        }
      ];
        meshFixture.script
        + ''
          report = "/run/idr-mesh-readiness/history/status.json"
          with subtest("the first member is active and unready while it waits for peers"):
              alpha.start()
              alpha.wait_for_unit("idr-etcd-rbac-main.service")
              alpha.wait_for_unit("history.service", timeout=120)
              alpha.wait_for_unit("multi-user.target", timeout=60)
              alpha.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              alpha.succeed("test $(systemctl show history -P SubState) = running")
              alpha.wait_until_succeeds(f"jq -e '.ready == false' {report}", timeout=10)
          setup_mesh()
          import shlex
          import time
          from datetime import timedelta
          client = "${config.nodes.alpha.system.services.reader.idr.mongodb-client.history.url}"
          def query(js):
              return inside("${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"} " + shlex.quote(client) + " -u history -p test-pass --quiet --eval " + shlex.quote(js), "reader")

          alpha.wait_for_unit("reader.service")
          for machine in members.values():
              machine.wait_until_succeeds(f"jq -e .ready {report}")
          alpha.wait_until_succeeds(query("db.messages.updateOne({_id:'keep'},{$setOnInsert:{msg:1}},{upsert:true,writeConcern:{w:'majority'}})"))
          alpha.succeed(inside("${import ./driver pkgs.pkgsLinux} " + shlex.quote(client) + " history ${config.nodes.alpha.system.services.reader.idr.mongodb-client.history.password.path} messages indexed", "reader"))
          data = [beta, gamma]

          def collector_sees_members(last_try):
              status, scrape = beta.execute(inside("curl --noproxy '*' -fsS --max-time 10 'http://${monitored.metrics.mongodb.address}${monitored.metrics.mongodb.path}'", "telemetry-collector"))
              if status != 0:
                  assert not last_try, f"scrape exited with status {status}"
                  return False
              fields: dict[str, dict[str, float]] = {"self": {}, "state": {}, "health": {}, "optimeDate": {}}
              for line in scrape.splitlines():
                  name, _, rest = line.partition("{")
                  labels, _, number = rest.rpartition("} ")
                  field = name.removeprefix("mongodb_members_")
                  if field != name and field in fields:
                      fields[field][labels] = float(number)
              own = [labels for labels, number in fields["self"].items() if number == 1]
              primaries = [labels for labels, number in fields["state"].items() if number == 1]
              secondaries = [labels for labels, number in fields["state"].items() if number == 2]
              # The alerts match the fields by all labels, and take the times as milliseconds.
              complete = len(own) == 1 and len(primaries) == 1 and len(secondaries) > 0 and all(
                  fields["health"].get(labels) == 1 and fields["optimeDate"].get(labels, 0) > 1e12
                  for labels in own + primaries + secondaries
              )
              assert complete or not last_try, f"incomplete member metrics: {fields}"
              return complete

          retry(collector_sees_members, timeout=timedelta(seconds=60))

          backup_state = "/var/lib/idr-mongodb-history-backup"

          # The backup's gauges, read with no more than the collector's group.
          def backup_gauges(member):
              copy = "/run/idr-telemetry/files/history/backup.prom"
              member.wait_until_succeeds(f"cmp {backup_state}/backup.prom {copy}", timeout=30)
              text = member.succeed(f"setpriv --reuid=nobody --regid=idr-telemetry --clear-groups cat {copy}")
              samples = [line.rsplit(" ", 1) for line in text.splitlines() if line and not line.startswith("#")]
              labels = '{idr_mongodb_cluster="${cluster}"}'
              gauges = {series.removeprefix("idr_mongodb_backup_").removesuffix(labels): float(value) for series, value in samples}
              # Any other series or label keeps its full name.
              assert gauges.keys() == {"due_timestamp_seconds", "triggered_timestamp_seconds", "started_timestamp_seconds", "completed_timestamp_seconds", "failed_timestamp_seconds", "duration_seconds"}, text
              return gauges

          def backups_inactive():
              for member in data:
                  member.wait_until_succeeds("test $(systemctl show history-backup -P ActiveState) = inactive", timeout=120)

          with subtest("one member makes a missed backup once the mesh decides on the lease"):
              snapshots = "find /var/lib/private/repository/buckets -name '*.pbm.json' -printf '%f\\n'"
              assert not beta.succeed(snapshots)
              for member in data:
                  member.succeed("systemctl stop history-backup.timer")
                  member.succeed("touch -d '2 years ago' /var/lib/systemd/timers/stamp-history-backup.timer")
                  # The backup's unit would start a stopped agent.
                  member.succeed("systemctl freeze idr-mesh-agent")
              for member in data:
                  member.wait_until_succeeds(inside("cat /run/idr-mesh/leases/mongodb-backup.json", "history") + " | jq -e '.until <= now'", timeout=30)
              for member in data:
                  member.succeed("systemctl start history-backup.timer")
              time.sleep(5)
              for member in data:
                  member.succeed("test $(systemctl show history-backup -P SubState) = condition")
                  # Each member expects the backup until it knows the lease.
                  member.wait_until_succeeds(f"grep '^idr_mongodb_backup_due_timestamp_seconds.* [1-9][0-9]*$' {backup_state}/backup.prom", timeout=10)
              for member in data:
                  member.succeed("systemctl thaw idr-mesh-agent")
              backups_inactive()
              [snapshot] = beta.succeed(snapshots).split()
              # What systemd knows of each run, apart from the gauges.
              results = {member.name: member.succeed("systemctl show history-backup -P Result").strip() for member in data}
              assert sorted(results.values()) == ["exec-condition", "success"], results
              outcomes = {member.name: backup_gauges(member) for member in data}
              [completed] = [outcome["completed_timestamp_seconds"] for outcome in outcomes.values() if outcome["completed_timestamp_seconds"] != 0]
              for member in data:
                  outcome = outcomes[member.name]
                  assert outcome["triggered_timestamp_seconds"] > 0, outcomes
                  # A member whose wait for the lease's decision expired still
                  # expects the backup, which the holder's run satisfies.
                  assert outcome["due_timestamp_seconds"] <= completed, outcomes
                  if results[member.name] == "success":
                      assert outcome["completed_timestamp_seconds"] >= outcome["triggered_timestamp_seconds"], outcomes
                      assert outcome["due_timestamp_seconds"] > 0 and outcome["duration_seconds"] > 0, outcomes
                      assert outcome["started_timestamp_seconds"] == outcome["failed_timestamp_seconds"] == 0, outcomes
                  else:
                      reported = {name for name, value in outcome.items() if value != 0}
                      assert reported - {"due_timestamp_seconds"} == {"triggered_timestamp_seconds"}, outcomes
                  stored = member.succeed(f"cat {backup_state}/*")
                  for secret in ["backup-test", "metrics-test", "test-admin", "test-pass", "SampleClusterKey", "public-test-access", "public-test-secret"]:
                      assert secret not in stored, f"{member.name} keeps {secret} in the backup's state"
              # As a start of the main unit does. systemd still knows the timer's trigger.
              for member in data:
                  member.succeed("systemctl start history-backup")
              assert beta.succeed(snapshots).split() == [snapshot]
              assert {member.name: backup_gauges(member) for member in data} == outcomes
          snapshot = snapshot.removesuffix(".pbm.json")
          alpha.succeed(query("if(db.messages.deleteOne({_id:'keep'}).deletedCount !== 1) quit(1)"))
          beta.succeed(f"idr-mongodb history pbm restore {shlex.quote(snapshot)} --ns=history.messages --wait --yes")
          alpha.succeed(query("if(db.messages.findOne({_id:'keep'}).msg !== 1) quit(1)"))
          primary = alpha.succeed(query("print(db.hello().primary.split('.')[0])")).strip().splitlines()[-1]
          machine = next(m for m in members.values() if primary == json.loads(m.succeed(inside("cat /run/idr-mesh/host/instance.json", "history")))["state"])
          survivors = [m for m in members.values() if m != machine]
          guard = "${lib.head config.nodes.alpha.system.services.history.idr.mesh.rolling.restartCheck}"
          for survivor in survivors:
              survivor.succeed(guard)
          machine.succeed("systemctl stop history.service")
          alpha.wait_until_succeeds(query("if(db.messages.findOne({_id:'keep'}).msg !== 1) quit(1); db.messages.insertOne({msg:2})"))
          for survivor in survivors:
              result, reason = survivor.execute(guard + " 2>&1")
              assert result != 0 and "Restart would lose" in reason, reason
          machine.succeed("systemctl start history.service")
          machine.wait_until_succeeds(f"jq -e .ready {report}")
          # The main unit's start has wanted the backup's unit, which ran nothing.
          backups_inactive()
          assert {member.name: backup_gauges(member) for member in data} == outcomes
          alpha.fail(query("db.getSiblingDB('other').messages.insertOne({msg:3})"))
        '';
    });
  };
}
