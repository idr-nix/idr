# People's access through an ingress, as the module's guide describes: a
# simulated OAuth provider on alpha, outside the mesh, issues access tokens
# through the device flow, and psql on alpha logs in at db.example.test,
# beta's Envoy gateway, with direct SSL. The member checks the tokens with
# the keys that it fetches through the same gateway's egress. A group's role
# reads, or also writes, its database alone; tokens without the group, for
# another audience or of another type are refused; a role that leaves the
# database's access loses it.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.postgresql-team = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (postgresqlFixture) psk;
      gatewayId = "cccccccccccc";
      issuer = "https://idp.example.test:8443";
      tunnel = "666666666666-idp";
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      # The provider's certificate, from an authority of its own.
      idp = pkgs.runCommand "postgresql-team-idp" {nativeBuildInputs = [pkgs.openssl];} ''
        mkdir $out
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj /CN=idp-ca -keyout ca.key -out $out/ca.pem 2>/dev/null
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=idp.example.test -keyout $out/idp.key -out idp.csr 2>/dev/null
        printf "subjectAltName=DNS:idp.example.test\n" > idp.ext
        openssl x509 -req -in idp.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 36500 -extfile idp.ext -out $out/idp.pem 2>/dev/null
        chmod 0644 $out/idp.key
      '';
      python = pkgs.python3.withPackages (ps: [ps.pyjwt ps.cryptography]);
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "postgresql-team";

      defaults = {
        networking.extraHosts = ''
          192.168.1.1 idp.example.test
          192.168.1.2 db.example.test
        '';
        security.pki.certificateFiles = ["${idp}/ca.pem"];
      };

      nodes = {
        alpha = {
          idr.etcd.clusters.main.rbac = nodes.beta.system.services.orders.idr.postgresql.etcd.rbac;
          systemd.services.idp = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${python}/bin/python3 ${./idp.py} ${issuer} 8443 ${idp}/idp.pem ${idp}/idp.key";
          };
          # The provider's name, as a resolver on the internet gives it.
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              address = "/idp.example.test/192.168.1.1";
              listen-address = "192.168.1.1";
              bind-interfaces = true;
              no-resolv = true;
            };
          };
          networking.firewall.allowedTCPPorts = [8443];
          networking.firewall.allowedUDPPorts = [53];
        };
        beta = {config, ...}: {
          networking.nameservers = ["192.168.1.1"];
          # As the base preset sets it.
          networking.firewall.filterForward = true;
          system.services.orders = {
            imports = [postgresqlFixture.orders];
            idr.postgresql = {
              oauth.enable = true;
              settings = {
                "pg_oauth_validator.audiences" = "postgres";
                "pg_oauth_validator.role_claim" = "groups";
                # The workload's bundle, which has the provider's authority.
                "pg_oauth_validator.ca_file" = "/etc/ssl/certs/ca-certificates.crt";
              };
              roles = {
                analysts.options.LOGIN = true;
                support.options.LOGIN = true;
              };
              databases = {
                shop = {
                  owner = "postgres";
                  access = {
                    analysts = "read";
                    support = "write";
                  };
                };
                other.owner = "postgres";
              };
              gateways.team.hba = [''shop analysts,support oauth issuer="${issuer}" scope="postgres" validator=pg_oauth_validator delegate_ident_mapping=1''];
            };
            idr.envoy.gateways.team = {
              id = gatewayId;
              inherit psk;
              ingress.certificates.tls-db = ./fixtures/db.enc.json;
              # The provider, outside the mesh, for its keys.
              egress = {
                domains = ["idp.example.test"];
                listeners = ["idp"];
                envoy.resources = {
                  listeners = [
                    {
                      name = "idp";
                      filter_chains = [
                        {
                          name = tunnel;
                          filters = [
                            {
                              name = "envoy.filters.network.tcp_proxy";
                              typed_config =
                                typed "filters.network.tcp_proxy.v3.TcpProxy"
                                // {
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
                                  address = "idp.example.test";
                                  port_value = 8443;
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
          };
          # support leaves the database's access.
          specialisation.revoked.configuration.system.services.orders.idr.postgresql.databases.shop.access = lib.mkForce {analysts = "read";};
          system.services.gateway = {
            imports = [
              top.self.modules.service.envoy
              config.system.services.orders.idr.envoy.gateways.team.module
            ];
            idr.network.links.physical.publish = [
              {
                proto = "tcp";
                port = 5432;
              }
            ];
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes [
              {
                proto = "tcp";
                port = 8443;
              }
            ];
            idr.mesh = {
              id = gatewayId;
            };
            idr.envoy.resources.listeners = [
              {
                name = "postgresql";
                address.socket_address = {
                  address = "::";
                  port_value = 5432;
                  ipv4_compat = true;
                };
                listener_filters = [
                  {
                    name = "envoy.filters.listener.tls_inspector";
                    typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                  }
                ];
                filter_chain_matcher.matcher_tree = {
                  input = {
                    name = "server-name";
                    typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
                  };
                  custom_match = {
                    name = "domains";
                    typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                  };
                };
              }
              {
                name = "idp";
                address.socket_address = {
                  address = "::";
                  port_value = 8443;
                };
              }
            ];
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        analysts = {"sub": "alice", "aud": "postgres", "scope": "postgres", "groups": ["analysts"], "client_id": "psql"}
        support = analysts | {"sub": "bob", "groups": ["support"]}

        # psql on alpha logs in through the gateway with the device flow; the
        # provider approves the pending code with the given claims. Whether
        # the login succeeded, and what it printed.
        def login(user, claims, sql, database="shop"):
            conninfo = f"host=db.example.test dbname={database} user={user} sslmode=verify-full sslrootcert=${./fixtures/ca.pem} sslnegotiation=direct oauth_issuer=${issuer} oauth_client_id=psql require_auth=oauth"
            alpha.succeed("rm -f /tmp/login.out /tmp/login.status")
            # libpq loads its device flow from libpq-oauth, by name.
            alpha.succeed(f"(set +e; LD_LIBRARY_PATH=${pkgs.postgresql_18.lib}/lib psql {shlex.quote(conninfo)} -XtAq -c {shlex.quote(sql)} > /tmp/login.out 2>&1; echo $? > /tmp/login.status) >/dev/null 2>&1 &")
            alpha.wait_until_succeeds("test -s /tmp/login.status || curl --silent --fail ${issuer}/pending | jq -e 'length == 1'", timeout=30)
            for code in json.loads(alpha.succeed("curl --silent --fail ${issuer}/pending")):
                alpha.succeed(f"curl --silent --fail --data-urlencode {shlex.quote('user_code=' + code)} --data-urlencode {shlex.quote('claims=' + json.dumps(claims))} ${issuer}/approve")
            alpha.wait_until_succeeds("test -s /tmp/login.status", timeout=60)
            return alpha.succeed("cat /tmp/login.status").strip() == "0", alpha.succeed("cat /tmp/login.out").strip()

        start_all()
        alpha.wait_for_unit("idp.service")
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SELECT pg_is_in_recovery()')\" = f", timeout=180)
        # The databases' access is applied last.
        beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -d shop -c 'SELECT count(*) > 0 FROM pg_default_acl')\" = t", timeout=60)
        beta.succeed("idr-postgresql orders -XAtq -d other -c 'SELECT 1'")
        query(beta, "CREATE TABLE entries (id int); INSERT INTO entries VALUES (1)", database="shop")
        query(beta, "CREATE TABLE secrets (id int)", database="other")
        wait_registered(beta, "gateway")
        # The gateway finds the member once the mesh names it, and the primary
        # once Patroni's API answers.
        beta.wait_until_succeeds("curl --silent --unix-socket /run/idr-envoy-gateway/admin http://localhost/stats | grep -q '^cluster.666666666666-postgresql.membership_healthy: 1$'", timeout=90)
        # Envoy's workers take the healthy primary a moment later: a login
        # that no rule allows reaches PostgreSQL then.
        alpha.wait_until_succeeds("(psql 'host=db.example.test dbname=shop user=nobody sslmode=verify-full sslrootcert=${./fixtures/ca.pem} sslnegotiation=direct' -c 'SELECT 1' 2>&1 || true) | grep -q 'pg_hba.conf rejects'", timeout=30)

        with subtest("a member of analysts reads the database through the gateway, as the group's role"):
            ok, out = login("analysts", analysts, "SELECT current_user, system_user, count(*) FROM entries")
            assert ok and out.splitlines()[-1] == "analysts|oauth:alice|1", out

        with subtest("the group's role does not write, and support's does"):
            ok, out = login("analysts", analysts, "INSERT INTO entries VALUES (2)")
            assert not ok and "permission denied" in out, out
            ok, out = login("support", support, "INSERT INTO entries VALUES (2)")
            assert ok, out

        with subtest("tokens without the group, for another audience or of another type are refused"):
            for claims in [analysts | {"groups": ["support"]}, analysts | {"aud": "other"}, analysts | {"_header": {"typ": "JWT"}}]:
                ok, out = login("analysts", claims, "SELECT 1")
                assert not ok, (claims, out)

        with subtest("no rule leads to another database"):
            ok, out = login("analysts", analysts, "SELECT 1", database="other")
            assert not ok and "pg_hba.conf" in out, out

        with subtest("a role that leaves the database's access loses it"):
            beta.succeed("/run/booted-system/specialisation/revoked/bin/switch-to-configuration test")
            beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c \"SELECT pg_has_role('support', 'shop:write', 'MEMBER')\")\" = f", timeout=60)
            ok, out = login("support", support, "SELECT count(*) FROM entries")
            assert not ok and "permission denied" in out, out
      '';
    });
  };
}
