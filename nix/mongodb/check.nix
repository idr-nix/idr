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
      nodes.beta.system.services.repository = lib.modules.importApply ../testing/s3.nix {
        inherit top psk;
        meshId = "888888888888";
        clients = ["666666666666"];
        buckets = ["snapshots"];
      };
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
      testScript =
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
          client = "${config.nodes.alpha.system.services.reader.idr.mongodb-client.history.url}"
          def query(js):
              return inside("${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"} " + shlex.quote(client) + " -u history -p test-pass --quiet --eval " + shlex.quote(js), "reader")

          alpha.wait_for_unit("reader.service")
          for machine in members.values():
              machine.wait_until_succeeds(f"jq -e .ready {report}")
          alpha.wait_until_succeeds(query("db.messages.updateOne({_id:'keep'},{$setOnInsert:{msg:1}},{upsert:true,writeConcern:{w:'majority'}})"))
          alpha.succeed(inside("${import ./driver pkgs.pkgsLinux} " + shlex.quote(client) + " history ${config.nodes.alpha.system.services.reader.idr.mongodb-client.history.password.path} messages indexed", "reader"))
          data = [beta, gamma]
          beta.wait_until_succeeds(inside("curl --noproxy '*' -fsS 'http://127.0.0.1:9216/metrics'", "history") + " | grep -E '^mongodb_members_state.*SECONDARY.* 2$'")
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
              for member in data:
                  member.succeed("systemctl thaw idr-mesh-agent")
              for member in data:
                  member.wait_until_succeeds("test $(systemctl show history-backup -P ActiveState) = inactive", timeout=120)
              [snapshot] = beta.succeed(snapshots).split()
              # As a start of the main unit does. systemd still knows the timer's trigger.
              for member in data:
                  member.succeed("systemctl start history-backup")
              assert beta.succeed(snapshots).split() == [snapshot]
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
          alpha.fail(query("db.getSiblingDB('other').messages.insertOne({msg:3})"))
        '';
    });
  };
}
