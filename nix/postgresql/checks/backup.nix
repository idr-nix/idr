# pgBackRest to an S3 service on the internet: Garage on alpha behind TLS,
# with a name that alpha's DNS server gives, through an egress on beta that
# passes the TLS connections on, as the module's guide shows. beta's member
# of `orders` archives WAL and takes its first full backup by age, and no
# other while the bucket is away; a restore through Patroni's custom
# bootstrap, as the guide describes, returns the cluster to a restore point;
# the restored cluster archives on its new timeline and moves to the next
# major.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.postgresql-backup = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (postgresqlFixture) psk value orders;
      promql = import ../../telemetry/checks/promql.nix {inherit lib;};
      monitored = nodes.beta.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.orders;
      s3 = import ./s3.nix {inherit pkgs lib;};
      key = s3.key "aaaa";
      egressId = "cccccccccccc";
      tunnel = "666666666666-s3";
      restore = {
        method = "pgbackrest";
        pgbackrest = {
          type = "name";
          target = "before-drop";
          target-timeline = "1";
          target-action = "promote";
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "postgresql-backup";

      nodes = {
        alpha = {
          imports = [s3.node];
          # The S3 service's name, as a resolver on the internet gives it.
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              address = "/s3.example.test/192.168.1.1";
              listen-address = "192.168.1.1";
              bind-interfaces = true;
              no-resolv = true;
            };
          };
          networking.firewall.allowedUDPPorts = [53];
        };
        beta = {config, ...}: {
          imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
          networking.nameservers = ["192.168.1.1"];
          # As the base preset sets it.
          networking.firewall.filterForward = true;
          system.services.orders = {config, ...}: {
            imports = [orders top.self.modules.service.envoy-gateways ./alert-tests.nix];
            idr.envoy.gateways.s3 = {
              id = egressId;
              inherit psk;
              egress = {
                domains = ["s3.example.test"];
                listeners = ["s3"];
                envoy.resources = {
                  listeners = [
                    {
                      name = "s3";
                      filter_chains = [
                        {
                          name = tunnel;
                          filters = [
                            {
                              name = "envoy.filters.network.tcp_proxy";
                              typed_config = {
                                "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                                stat_prefix = tunnel;
                                cluster = tunnel;
                              };
                            }
                          ];
                        }
                      ];
                    }
                  ];
                  clusters = [
                    {
                      name = tunnel;
                      type = "LOGICAL_DNS";
                      load_assignment = {
                        cluster_name = tunnel;
                        endpoints = [
                          {
                            lb_endpoints = [
                              {
                                endpoint.address.socket_address = {
                                  address = "s3.example.test";
                                  port_value = 443;
                                };
                              }
                            ];
                          }
                        ];
                      };
                    }
                  ];
                };
              };
            };
            idr.secrets.s3-key-secret = value key.secret;
            idr.postgresql.pgbackrest = {
              enable = true;
              settings.global =
                s3.repository "/orders"
                // {
                  repo1-s3-key = key.id;
                  repo1-s3-key-secret = config.idr.secrets.s3-key-secret;
                  repo1-retention-full = 2;
                };
              # How long the loop waits for a repository that is away.
              settings."global:info".io-timeout = 10;
            };
          };
          system.services.egress = {
            imports = [
              top.self.modules.service.envoy
              config.system.services.orders.idr.envoy.gateways.s3.module
            ];
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes {
              https = {
                proto = "tcp";
                port = 443;
              };
            };
            idr.mesh = {
              id = egressId;
            };
            idr.envoy.resources.listeners = [
              {
                name = "s3";
                address.socket_address = {
                  address = "::";
                  port_value = 443;
                };
              }
            ];
          };
          specialisation = {
            restore.configuration.system.services.orders.idr.postgresql.patroni.settings.bootstrap = restore;
            upgrade.configuration.system.services.orders.idr.postgresql.package = pkgs.postgresql_19;
          };
        };
      };

      testScript = assert promql.tested "orders" nodes.beta.system.services.orders {
        inherit (monitored.alerts) idr-postgresql-backup idr-postgresql-patroni;
      }; ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        # A line of a metrics file, as the collector reads it.
        def collected(file, line, timeout=60):
            beta.wait_until_succeeds(f"grep -q {shlex.quote(line)} /run/idr-telemetry/files/orders/{file}.prom", timeout=timeout)

        def archived(segment):
            with beta.nested(f"waiting for {segment} in the archive"):
                retry(lambda _: query(beta, f"SELECT last_archived_wal >= '{segment}' FROM pg_stat_archiver") == "t", 60)

        start_all()
        ${s3.setup "alpha" {
          backup = {
            inherit key;
            grants = ["--read" "--write" "--owner"];
          };
        }}
        alpha.wait_for_unit("orders-store.service")
        beta.wait_for_unit("orders.service")
        beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SELECT pg_is_in_recovery()')\" = f", timeout=180)

        with subtest("the member reaches the bucket by its name through the egress, with the bucket's certificate"):
            wait_registered(beta, "egress")
            beta.wait_until_succeeds(inside("curl --silent --max-time 5 --cacert ${s3.certificates}/ca.pem https://s3.example.test/", "orders"), timeout=60)
            # The loop's first pass may have come before the egress, and it
            # tries again after five minutes.
            beta.succeed("systemctl restart orders-backup.service")

        with subtest("the primary takes its first full backup by age"):
            beta.wait_until_succeeds("grep -q '^idr_postgresql_backup_end_seconds{repo=\"1\",type=\"full\"}' /var/lib/postgresql-orders/backup.prom", timeout=180)
            beta.succeed("idr-postgresql orders pgbackrest info | grep -q 'full backup'")
            collected("pgbackrest", '^idr_postgresql_backup_end_seconds{repo="1",type="full"} [1-9]')
            collected("pgbackrest", "^idr_postgresql_backup_failing 0$")

        with subtest("the primary reports the schedule that its backups have to keep"):
            for kind, seconds in {"full": 604800, "diff": 86400, "incr": 0}.items():
                collected("pgbackrest", f'^idr_postgresql_backup_interval_seconds{{type="{kind}"}} {seconds}$')

        with subtest("the primary archives WAL"):
            query(beta, "CREATE TABLE a (id int); INSERT INTO a SELECT generate_series(1, 10)")
            query(beta, "SELECT pg_create_restore_point('before-drop')")
            query(beta, "DROP TABLE a; CREATE TABLE b (id int); INSERT INTO b VALUES (1)")
            archived(query(beta, "SELECT pg_walfile_name(pg_switch_wal())"))
            collected("postgresql", "^idr_postgresql_archive_failing 0$")

        with subtest("a repository that is away while the loop reads it gets no second full backup"):
            alpha.succeed("systemctl stop garage.service")
            beta.succeed("systemctl restart orders-backup.service")
            beta.wait_until_succeeds("pgrep --full '[p]gbackrest stanza-create'", timeout=60)
            alpha.succeed("systemctl start garage.service")
            beta.wait_until_succeeds("grep -q '^idr_postgresql_backup_failing 1$' /var/lib/postgresql-orders/backup.prom", timeout=120)
            collected("pgbackrest", "^idr_postgresql_backup_failing 1$")
            # Rather than wait five minutes for the next pass.
            beta.succeed("systemctl restart orders-backup.service")
            collected("pgbackrest", "^idr_postgresql_backup_failing 0$", timeout=120)
            assert len(json.loads(beta.succeed("idr-postgresql orders pgbackrest info --output=json"))[0]["backup"]) == 1

        with subtest("a restore through Patroni's bootstrap returns to the restore point"):
            # Each start of the only member begins a timeline. The restore takes
            # the one after it, although it follows the first.
            beta.succeed("systemctl restart orders.service")
            retry(lambda _: leads(beta), 60)
            beta.succeed("/run/booted-system/specialisation/restore/bin/switch-to-configuration test")
            beta.succeed("systemctl stop orders.service")
            beta.succeed("printf '666666666666\\nYes I am aware\\n' | idr-postgresql orders patronictl remove 666666666666")
            beta.succeed("mv /var/lib/private/postgresql-orders/pgdata /var/lib/private/postgresql-orders/pgdata-before-restore")
            beta.succeed("systemctl start orders.service")
            beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SELECT pg_is_in_recovery()')\" = f", timeout=180)
            assert query(beta, "SELECT count(*) FROM a") == "10"
            assert query(beta, "SELECT to_regclass('b') IS NULL") == "t"

        with subtest("the restored cluster archives on its new timeline"):
            timeline = query(beta, "SELECT timeline_id FROM pg_control_checkpoint()")
            assert int(timeline) > 2, timeline
            archived(query(beta, "SELECT pg_walfile_name(pg_switch_wal())"))
            # The upgrade requires the timeline's history, which Patroni may
            # publish only after the new timeline archives WAL.
            retry(lambda _: any("before-drop" in item[2] for item in patroni(beta, "/history")), 60)

        with subtest("the restored member moves to the next major"):
            beta.succeed("systemctl stop orders.service")
            beta.succeed("idr-postgresql orders upgrade /run/booted-system/specialisation/upgrade")
      '';
    });
  };
}
