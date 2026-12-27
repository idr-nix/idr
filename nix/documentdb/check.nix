top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.documentdb-postgresql = pkgs.testers.runNixOSTest ({
      nodes,
      meshFixture,
      postgresqlFixture,
      ...
    }: let
      inherit (postgresqlFixture) orders psk client value;
      gatewayId = "c0c0c0c0c0c0";
      people = pkgs.runCommand "documentdb-people" {nativeBuildInputs = [pkgs.step-cli];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step certificate create People root.crt root.key --profile root-ca --no-password --insecure --not-after 87600h
        for group in analysts guests; do
          step certificate create alice@example.test "$group.crt" "$group.key" --profile leaf --ca root.crt --ca-key root.key \
            --san "urn:idr:group:$group" --no-password --insecure --not-after 87600h
          cat "$group.crt" "$group.key" > "$group.pem"
        done
      '';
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
          users.alice = {
            access = "readAnyDatabase";
            password = value "Example_Person12345!";
          };
          gateways.team = {
            ca = "${people}/root.crt";
            groups = ["analysts"];
          };
        };
        idr.envoy.gateways.team = {
          id = gatewayId;
          inherit psk;
          ingress.certificates.tls-db = ../postgresql/checks/fixtures/db.enc.json;
        };
        idr.postgresql.databases.postgres.sql = "SELECT documentdb_api.create_collection('messages','events');";
      };
      nodes.alpha = {
        networking.extraHosts = "192.168.1.2 db.example.test";
        system.services.reader = {
          imports = [client nodes.beta.system.services.orders.idr.documentdb.clients.messages.module];
          idr.mesh.id = "777777777777";
        };
      };
      nodes.beta = {
        networking.firewall.filterForward = true;
        system.services.ingress = {
          imports = [top.self.modules.service.envoy nodes.alpha.system.services.orders.idr.documentdb.gateways.team.module];
          idr.mesh.id = gatewayId;
          idr.network.links.physical.publish.documentdb = {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            port = 27017;
          };
          idr.envoy.resources.listeners = [
            {
              name = "mongodb";
              address.socket_address = {
                address = "::";
                port_value = 27017;
                ipv4_compat = true;
              };
              listener_filters = [
                {
                  name = "envoy.filters.listener.tls_inspector";
                  typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
                }
              ];
              filter_chain_matcher.matcher_tree = {
                input = {
                  name = "server-name";
                  typed_config."@type" = "type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.ServerNameInput";
                };
                custom_match = {
                  name = "domains";
                  typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                };
              };
            }
          ];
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
              machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/orders/status.json", timeout=120)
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
          beta.wait_for_unit("ingress.service")
          def person(group, password="Example_Person12345!"):
              return ("${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"} 'mongodb://db.example.test/messages?tls=true&directConnection=true&authSource=admin&authMechanism=SCRAM-SHA-256&serverSelectionTimeoutMS=5000' "
                      f"--tlsCAFile ${../postgresql/checks/fixtures/ca.pem} --tlsCertificateKeyFile ${people}/{group}.pem "
                      f"--quiet -u alice -p '{password}' --eval 'if(!db.events.findOne({{x:1}})) quit(1)'")
          alpha.wait_until_succeeds(person("analysts"), timeout=60)
          alpha.fail(person("guests"), person("analysts", "wrong"))
          names = {m: json.loads(m.succeed("cat /var/lib/idr-mesh-names/orders.json"))["state"] for m in members.values()}
          status = inside("curl -fsS --noproxy '*' http://[::1]:8008/primary", "orders")
          standby = inside("curl -fsS --noproxy '*' http://[::1]:8008/synchronous", "orders")
          leader = next(m for m in members.values() if m.execute(status)[0] == 0)
          target = next(m for m in members.values() if m != leader)
          # In a collection with a document, only the index jobs build an index.
          def scheduled(machine, name, order):
              index = json.dumps({"createIndexes": "events", "indexes": [{"key": {"x": order}, "name": name}]})
              query(machine, f"SELECT documentdb_api.create_indexes_background('messages', '{index}')")
              retry(lambda _: query(machine, f"SELECT index_is_valid FROM documentdb_api_catalog.collection_indexes WHERE (index_spec).index_name = '{name}'") == "t", timeout_seconds=30)
              assert query(machine, "SELECT count(*) FROM cron.job_run_details") == "0"
          scheduled(leader, "before", 1)
          # As after a package update. The script from this version is empty.
          query(leader, "UPDATE pg_extension SET extversion = '1.1-0' WHERE extname = 'documentdb_core'")
          target.wait_until_succeeds(standby)
          # The running client still trusts only the first CA. Rotate during
          # switchover so its next connection needs the new gateway's chain.
          proxy = "systemctl show -P InvocationID 'reader-documentdb-*.service'"
          running = alpha.succeed(proxy).strip()
          assert running
          gateway = "[::1]:${toString nodes.alpha.system.services.orders.idr.documentdb.port}"
          chain = inside(f"${lib.getExe pkgs.pkgsLinux.openssl} s_client -connect '{gateway}' -showcerts </dev/null 2>/dev/null", "orders") + " | grep -c 'BEGIN CERTIFICATE'"
          target.wait_until_succeeds(chain + " | grep -x 1", timeout=60)
          for machine in members.values():
              machine.succeed(
                  'printf %s public-test-rotated > "$(jq -r .secret /etc/idr-mesh/tls/orders/certificates.json)"',
                  "systemctl start --no-block idr-mesh-tls@orders.service",
              )
          alpha.succeed(f"idr-postgresql orders patronictl switchover 666666666666 --candidate {names[target]} --force")
          target.wait_until_succeeds(status)
          scheduled(target, "after", -1)
          retry(lambda _: query(target, "SELECT every(installed_version = default_version) FROM pg_available_extensions WHERE name LIKE 'documentdb%'") == "t", timeout_seconds=30)
          leader.wait_until_succeeds(standby, timeout=60)
          target.wait_until_succeeds(chain + " | grep -x 2", timeout=90)
          # A new SQL session checks each login's access to the indexes. An older
          # one keeps what it has looked up.
          alpha.wait_until_succeeds(mongo_query("if(!db.events.findOne({x:1})) quit(1); db.events.insertOne({x:2})"), timeout=60)
          alpha.wait_until_succeeds(person("analysts"), timeout=60)
          assert alpha.succeed(proxy).strip() == running
        '';
    });
  };
}
