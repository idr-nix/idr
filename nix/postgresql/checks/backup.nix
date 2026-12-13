# pgBackRest to an S3 service on the internet: Garage on alpha behind TLS,
# with a name that alpha's DNS server gives, through an egress on beta that
# passes the TLS connections on, as the module's guide shows. beta's member
# of `orders` archives WAL and takes its first full backup by age; a restore
# through Patroni's custom bootstrap, as the guide describes, returns the
# cluster to a restore point; the restored cluster archives on its new
# timeline.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.postgresql-backup = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (postgresqlFixture) psk value orders;
      s3 = import ./s3.nix {inherit pkgs lib;};
      key = s3.key "aaaa";
      egressId = "cccccccccccc";
      tunnel = "666666666666-s3";
      restore = {
        method = "pgbackrest";
        pgbackrest = {
          type = "name";
          target = "before-drop";
          target-action = "promote";
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "postgresql-backup";

      nodes = {
        alpha = {
          imports = [s3.node];
          idr.etcd.clusters.main.rbac = nodes.beta.system.services.orders.idr.postgresql.etcd.rbac;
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
          networking.nameservers = ["192.168.1.1"];
          # As the base preset sets it.
          networking.firewall.filterForward = true;
          system.services.orders = {config, ...}: {
            imports = [orders top.self.modules.service.envoy-gateways];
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
            };
          };
          system.services.egress = {
            imports = [
              top.self.modules.service.envoy
              config.system.services.orders.idr.envoy.gateways.s3.module
            ];
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes [
              {
                proto = "tcp";
                port = 443;
              }
            ];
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
          specialisation.restore.configuration.system.services.orders.idr.postgresql.patroni.settings.bootstrap = restore;
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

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
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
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

        with subtest("the primary archives WAL"):
            query(beta, "CREATE TABLE a (id int); INSERT INTO a SELECT generate_series(1, 10)")
            query(beta, "SELECT pg_create_restore_point('before-drop')")
            query(beta, "DROP TABLE a; CREATE TABLE b (id int); INSERT INTO b VALUES (1)")
            archived(query(beta, "SELECT pg_walfile_name(pg_switch_wal())"))
            beta.wait_until_succeeds("grep -q '^idr_postgresql_archive_failing 0$' /var/lib/postgresql-orders/metrics.prom", timeout=30)

        with subtest("a restore through Patroni's bootstrap returns to the restore point"):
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
            assert int(timeline) > 1, timeline
            archived(query(beta, "SELECT pg_walfile_name(pg_switch_wal())"))
      '';
    });
  };
}
