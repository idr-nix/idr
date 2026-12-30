top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.gatus = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      id = "6a7000000001";
      passwordId = "6a7000000002";
      inherit (postgresqlFixture) psk;
      cadence = {
        group = "api";
        interval = "1s";
      };
      probe =
        cadence
        // {
          conditions = ["[STATUS] == 200"];
        };
      selfCheck =
        probe
        // {
          name = "Self";
          url = "http://[::1]:8080/health";
        };
    in {
      name = "gatus";
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];

      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.monitor = {
          imports = [
            top.self.modules.service.gatus
            nodes.alpha.system.services.orders.idr.postgresql.clients.monitor.module
            nodes.alpha.system.services.app.idr.gatus-endpoints.checkout.module
            nodes.alpha.system.services.app.idr.gatus-endpoints.listener.module
            nodes.alpha.system.services.app.idr.mesh.peers.${id}.module
          ];
          idr.mesh = {
            inherit id;
            singleton.enable = true;
          };
          idr.gatus.postgresql.client = "monitor";
        };
      };
      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.mesh.peers.${passwordId} = {
            inherit psk;
            inbound.postgresql = {
              proto = "tcp";
              port = 5432;
            };
          };
          idr.postgresql.roles.probe.password = postgresqlFixture.value "first";
          idr.postgresql.databases.probe = {};
          idr.postgresql.patroni.settings.postgresql.pg_hba = ["host probe probe all scram-sha-256"];
          idr.postgresql.clients.monitor = {
            meshId = id;
            inherit psk;
          };
        };
        app = {
          imports = [top.self.modules.service.gatus-endpoints];
          idr.mesh.peers.${id}.psk = psk;
          idr.mesh.healthChecks = {
            missing.http = {
              port = 8080;
              path = "/missing";
              status = 404;
            };
            listening.tcp.port = 8080;
          };
          idr.gatus-endpoints.checkout = {
            healthCheck = "missing";
            settings = cadence // {name = "Checkout";};
          };
          idr.gatus-endpoints.listener = {
            healthCheck = "listening";
            settings = cadence;
          };
        };
        monitor.idr.gatus.settings.endpoints = [selfCheck];
      };
      nodes.beta = {
        specialisation.paused.configuration.system.services = {
          db-status.idr.gatus.postgresql.password = postgresqlFixture.value "second:key";
          monitor.idr.gatus.settings.endpoints = [(selfCheck // {enabled = false;})];
          local-status.idr.gatus.settings.endpoints = [
            (probe
              // {
                name = "Page";
                url = "http://[::1]:8080/";
              })
          ];
        };
        system.services.db-status = {
          imports = [
            top.self.modules.service.gatus
            nodes.alpha.system.services.orders.idr.mesh.peers.${passwordId}.module
          ];
          idr.gatus = {
            postgresql = {
              host = "${nodes.alpha.system.services.orders.idr.mesh.id}.mesh";
              database = "probe";
              user = "probe";
              password = lib.mkDefault (postgresqlFixture.value "first");
              sslmode = "disable";
            };
            settings.endpoints = [selfCheck];
          };
        };
        idr.network.namespaces.local-status = {};
        system.services.local-status = {
          imports = [top.self.modules.service.gatus];
          idr.network.join = "local-status";
          idr.dataDirs.default.path = "/srv/local-status";
          idr.gatus.settings = {
            storage.type = "sqlite";
            endpoints = [selfCheck];
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        def history(key, service="monitor"):
            return inside(f"curl -gfsS --max-time 3 http://[::1]:8080/api/v1/endpoints/api_{key}/statuses", service)

        healthy = " | jq -e '.results[-1].success == true'"
        checkout = history("checkout")
        metrics = inside("curl -gfsS --max-time 3 http://[::1]:8080/metrics", "monitor")
        with subtest("only the owner probes the application through its mesh grant"):
            alpha.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.succeed("systemctl start app.service")
            alpha.wait_until_succeeds(checkout + healthy, timeout=120)
            assert json.loads(alpha.succeed(checkout))["results"][-1]["status"] == 404
            alpha.wait_until_succeeds(history("listener") + healthy, timeout=30)
            scores = alpha.succeed("systemd-analyze security --no-pager --threshold=15 monitor.service")
            print([line for line in scores.splitlines() if "exposure level" in line])
            alpha.wait_until_succeeds(history("self") + healthy, timeout=30)
            address = alpha.wait_until_succeeds(inside("getent ahostsv6 ${id}.mesh"), timeout=60).split()[0]
            alpha.fail(request(address))
            beta.start()
            beta.wait_for_unit("idr-mesh-netns@monitor.service")
            beta.fail("systemctl is-active idr-mesh-active@monitor.target")

        with subtest("a private monitor keeps its own SQLite history without mesh registration"):
            local = history("self", "local-status")
            beta.wait_until_succeeds(local + healthy, timeout=30)
            first = json.loads(beta.succeed(local))["events"][0]
            beta.succeed("systemctl restart local-status.service")
            beta.wait_until_succeeds(local + healthy, timeout=30)
            assert first == json.loads(beta.succeed(local))["events"][0]
            beta.fail("test -e /run/idr-mesh-agent/registered/local-status")

        with subtest("the application outage is visible in the API and telemetry"):
            alpha.succeed("systemctl stop app.service")
            alpha.wait_until_succeeds(checkout + """ | jq -e '.events[-1].type == "UNHEALTHY"'""", timeout=45)
            alpha.wait_until_succeeds(history("listener") + """ | jq -e '.results[-1].success == false'""", timeout=30)
            outage = json.loads(alpha.succeed(checkout))["events"][-1]
            alpha.wait_until_succeeds(metrics + """ | grep '^gatus_results_endpoint_success{.*key="api_checkout".*} 0$'""", timeout=30)
            previous = json.loads(alpha.succeed(history("self")))["results"][-1]

        with subtest("an older standby cannot erase a check it has never seen"):
            alpha.succeed("systemctl stop idr-mesh-netns@monitor.service")
            beta.wait_until_succeeds("journalctl -b -u monitor.service | grep -F 'would purge endpoint history'", timeout=60)
            beta.fail("systemctl is-active monitor.service")
            alpha.succeed("systemctl start app.service")

        with subtest("disabling that check permits takeover and keeps both histories"):
            invocation = "systemctl show local-status.service -P InvocationID"
            before = beta.succeed(invocation).strip()
            probe = history("self", "db-status")
            beta.wait_until_succeeds(probe + healthy, timeout=60)
            config_file = "stat -c '%i %y' /run/gatus-db-status/config.yaml"
            unchanged = beta.succeed(config_file)
            start = json.loads(beta.succeed(probe))["events"][0]
            query(alpha, "ALTER ROLE probe PASSWORD 'second:key'")
            beta.succeed("/run/booted-system/specialisation/paused/bin/switch-to-configuration test", timeout=90)
            beta.wait_until_succeeds(checkout + healthy, timeout=60)
            beta.wait_until_succeeds(history("listener") + healthy, timeout=30)
            events = json.loads(beta.succeed(checkout))["events"]
            assert outage in events and events[-1]["type"] == "HEALTHY", events
            assert previous in json.loads(beta.succeed(history("self")))["results"]
            observed = beta.succeed(metrics)
            assert 'key="api_checkout"' in observed and 'key="api_self"' not in observed
            alpha.fail("systemctl is-active monitor.service")

        with subtest("new connections use the replacement password without a Gatus reload"):
            assert beta.succeed(config_file) == unchanged
            assert "t" in query(alpha, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename='probe'")
            beta.wait_until_succeeds(probe + healthy, timeout=30)
            assert start == json.loads(beta.succeed(probe))["events"][0]

        with subtest("the same deployment adds a live check without restarting the private monitor"):
            beta.wait_until_succeeds(history("page", "local-status") + healthy, timeout=60)
            assert before and beta.succeed(invocation).strip() == before
            assert first == json.loads(beta.succeed(local))["events"][0]
      '';
    });
  };
}
