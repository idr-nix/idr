# Authelia on beta with its users and groups from IDR LDAP on alpha: LDAPS
# through an egress on beta, which resolves the name with the deployment's
# DNS, verified against the deployment's CA, the host firewall that lets
# beta's address in, a reader account for the searches, and LDAP's outages.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-ldap = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures file psk ingressId autheliaId hosts;
      egressId = "cccccccccccc";
      ldaps = "${autheliaId}-ldaps";
      # Only the deployment's CA, for Authelia to trust.
      authorities = pkgs.runCommand "authelia-test-authorities" {} ''
        mkdir "$out"
        cp ${fixtures}/ca.pem "$out/"
      '';
      # Public test passwords: <uid>-ldap-password.
      user = uid: groups: hash: {
        firstName = uid;
        lastName = "Test";
        mail = "${uid}@example.test";
        hashedPassword = hash;
        inherit groups;
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-ldap";

      nodes = {
        alpha = {
          config,
          nodes,
          ...
        }: {
          imports = [top.self.modules.nixos.ldap];
          virtualisation.memorySize = lib.mkForce 1536;
          system.services.ingress = autheliaFixture.ingress [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.whoami.idr.envoy.gateways.public.module
          ];
          idr.secrets = {
            ldap-cert = file "ldap.crt";
            ldap-cert-key = file "ldap.key";
            ldap-root = {
              exec = "printf %s '{CRYPT}$6$authelia-autheli$VC763cxHTiRXYY5NpQ.zJbsg3dBmaa6I7eyZX7/9h.20Kci1JsBw5U6cKMIlMuMDzmmHQV/1u8d2T7DYaTe2j.'";
              secrets = {};
            };
          };
          idr.ldap.main = {
            secondLevelDomain = "example";
            topLevelDomain = "test";
            cert = config.idr.secrets.ldap-cert;
            certKey = config.idr.secrets.ldap-cert-key;
            rootPassword = config.idr.secrets.ldap-root;
            # The egress's connections leave beta with its address.
            allowedIPs = [hosts.beta];
            readers = ["authelia"];
            users = {
              alice = user "alice" ["admins"] "$6$authelia-alice$i1Etx638sSARQFp5u0e/SORtKLkLbtChj6jB8ev.yxFdyRlvgUvM.DHAVEL/0hZZLC/qtVHiMtEYXobLN7xIc1";
              bob = user "bob" ["staff"] "$6$authelia-bob$O9fUsb6/sl5VByeWzDQM3t.K.lEorx7F1Ei37QcU4Lt3xmk0aV9UBRyHfO0LIW/MOA/5H0Q3MpjkOCzgEHdoG/";
              authelia = user "authelia" [] "$6$authelia-autheli$VC763cxHTiRXYY5NpQ.zJbsg3dBmaa6I7eyZX7/9h.20Kci1JsBw5U6cKMIlMuMDzmmHQV/1u8d2T7DYaTe2j.";
            };
          };
          containers.ldap-main.config.system.stateVersion = "26.11";
          # The deployment's DNS, which names the directory.
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              listen-address = hosts.alpha;
              bind-dynamic = true;
              no-resolv = true;
              host-record = ["ldap.example.test,${hosts.alpha}"];
            };
          };
          networking.firewall.allowedUDPPorts = [53];
        };
        beta = {config, ...}: {
          environment.systemPackages = [pkgs.openldap pkgs.openssl];
          environment.variables.LDAPTLS_CACERT = "${fixtures}/ca.pem";
          # The deployment's DNS, also for the workload's resolvers.
          networking.nameservers = [hosts.alpha];
          idr.mesh.internet.nameservers = [hosts.alpha];
          system.services.auth = {
            imports = [top.self.modules.service.authelia autheliaFixture.examples.ldap];
            idr.mesh.id = autheliaId;
            idr.authelia.settings.certificates_directory = "${authorities}";
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
            # LDAPS on alpha, through the egress, as the README shows.
            idr.envoy.gateways.outbound = {
              id = egressId;
              inherit psk;
              egress = {
                domains = ["ldap.example.test"];
                listeners = ["ldaps"];
                envoy.resources = {
                  listeners = [
                    {
                      name = "ldaps";
                      filter_chains = [
                        {
                          name = ldaps;
                          filters = [
                            {
                              name = "envoy.filters.network.tcp_proxy";
                              typed_config = {
                                "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                                stat_prefix = ldaps;
                                cluster = ldaps;
                              };
                            }
                          ];
                        }
                      ];
                    }
                  ];
                  clusters = [
                    {
                      name = ldaps;
                      type = "LOGICAL_DNS";
                      load_assignment = {
                        cluster_name = ldaps;
                        endpoints = [
                          {
                            lb_endpoints = [
                              {
                                endpoint.address.socket_address = {
                                  address = "ldap.example.test";
                                  port_value = 636;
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
          system.services.egress = {
            imports = [
              top.self.modules.service.envoy
              config.system.services.auth.idr.envoy.gateways.outbound.module
            ];
            idr.mesh = {
              id = egressId;
              internet = {
                enable = true;
                allow = [
                  {
                    proto = "tcp";
                    port = 636;
                    destinations = [hosts.alpha];
                  }
                ];
              };
            };
            idr.envoy.resources.listeners = [
              {
                name = "ldaps";
                address.socket_address = {
                  address = "::";
                  port_value = 636;
                };
              }
            ];
          };
          system.services.whoami = {
            imports = [autheliaFixture.whoami];
            idr.mesh.id = "555555555555";
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          base = "dc=example,dc=test"
          search = "ldapsearch -LLL -H ldaps://ldap.example.test "

          def ready():
              wait_registered(beta, "egress")
              beta.wait_for_unit("auth.service")
              wait_registered(beta, "auth")
              wait_registered(beta, "whoami")
              portal_ready()

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.wait_until_succeeds("nixos-container run ldap-main -- systemctl is-active openldap.service", timeout=120)
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          ready()

          with subtest("the reader account searches users and groups, without password hashes"):
              reader = search + f"-D uid=authelia,ou=users,{base} -w authelia-ldap-password -b {base} "
              users = beta.succeed(reader + "'(objectClass=inetOrgPerson)' uid")
              assert "uid: alice" in users and "uid: bob" in users, users
              groups = beta.succeed(reader + "'(&(uniqueMember=uid=alice,ou=users,dc=example,dc=test)(objectClass=groupOfUniqueNames))' cn")
              assert "cn: admins" in groups, groups
              assert "userPassword" not in beta.succeed(reader + "'(uid=alice)' userPassword")
              # An ordinary user still sees only their own entry.
              own = beta.succeed(search + f"-D uid=bob,ou=users,{base} -w bob-ldap-password -b {base} '(objectClass=inetOrgPerson)' uid")
              assert "uid: bob" in own and "uid: alice" not in own, own

          with subtest("Authelia reaches LDAPS by name through its egress, with beta's address"):
              status, _, _ = login("alice", "alice", "alice-ldap-password")
              assert status == 200, status
              # allowedIPs lets in only beta's IPv6 address, which the
              # egress's connections leave with; beta's IPv4 address stays
              # out.
              beta.fail("timeout 5 openssl s_client -connect 192.168.1.1:636 < /dev/null")
              beta.succeed("timeout 5 openssl s_client -connect [${hosts.alpha}]:636 < /dev/null")
              status, _, body = https("app.example.test", "/", "alice")
              assert status == 200 and "Remote-User: alice" in body and "Remote-Groups: admins" in body, body

          with subtest("wrong passwords, other groups and the reader account itself do not get in"):
              assert login("mallory", "alice", "bob-ldap-password")[0] == 401
              assert login("bob", "bob", "bob-ldap-password")[0] == 200
              assert https("app.example.test", "/", "bob")[0] == 403
              assert login("reader", "authelia", "authelia-ldap-password")[0] == 401

          with subtest("while LDAP is down, nobody new gets in, and Authelia recovers by itself"):
              alpha.succeed("systemctl stop container@ldap-main.service")
              assert login("late", "alice", "alice-ldap-password")[0] != 200
              assert https("app.example.test", "/", "late", options="--header 'Accept: application/json'")[0] == 401
              # A restart without LDAP fails, and keeps retrying.
              before = beta.succeed("systemctl show auth.service --property=InvocationID --value").strip()
              beta.succeed("systemctl restart --no-block auth.service")
              # Its start fails, and systemd starts it again.
              for _ in range(2):
                  beta.wait_until_succeeds(f"test $(systemctl show auth.service --property=InvocationID --value) != {before}", timeout=60)
                  before = beta.succeed("systemctl show auth.service --property=InvocationID --value").strip()
              beta.fail("systemctl is-active auth.service")
              assert https("app.example.test", "/", "alice")[0] == 503
              alpha.succeed("systemctl start container@ldap-main.service")
              alpha.wait_until_succeeds("nixos-container run ldap-main -- systemctl is-active openldap.service", timeout=120)
              ready()
              assert login("late", "alice", "alice-ldap-password")[0] == 200
              assert https("app.example.test", "/", "late")[0] == 200
        '';
    });
  };
}
