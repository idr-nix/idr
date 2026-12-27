top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.ldap-directory = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      team = builtins.fromTOML (builtins.readFile ./fixtures/ldap/team.toml);
      ldap = lib.modules.importApply ../service-module.nix (top // {idr-lib = top.idr-lib // {inherit team;};});
      inherit (meshFixture) instances;
      id = "aaaaaaaaaaaa";
      psk.exec = "printf %s ${meshFixture.psk}";
      current.exec = "printf reader-old";
      next.exec = "printf reader-new";
      replicas = lib.genAttrs ["directory" "directory2"];
      values = [
        "$y$jBT$i/Q8yyXxETpLKwKYZTicE0$wxfoPjVivejS0/wDISEFYM1bGL2VVq5SePGXSx68GS."
        "{ARGON2}$argon2id$v=19$m=65536,t=2,p=1$wvYVBW6Svr7GwpwF1mz7Ig$figcLNMi1umqcHhUw9nbmKEYhH7JyXfID2vWGWLINhg"
      ];
      truncated = lib.removeSuffix "." (lib.head values);
      # A public fixture for a hash that reaches LDAP as a runtime credential.
      hash = value: {exec = "printf %s ${lib.escapeShellArg value}";};
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ldap-directory";
      nodes.alpha = {
        system.services =
          replicas (_: {
            imports = [ldap];
            idr.mesh = {
              inherit id;
              peers.${instances.alpha.id}.psk = psk;
            };
            idr.ldap = {
              domain = "example.com";
              port = 1389;
              clients.reader = {
                meshId = instances.beta.id;
                inherit psk;
                passwords = [current];
              };
              clients.other = {
                meshId = instances.beta.id;
                inherit psk;
                passwords = [{exec = "true";}];
              };
              users.alice = {
                mail = "alice@example.com";
                passwordHashes = lib.mkDefault (map hash (values ++ [truncated]));
              };
              users.additional = {
                uid = "guest";
                firstName = "Extra";
                lastName = "Reader";
                mail = "guest@example.com";
                passwordHashes = [(hash (lib.last values))];
              };
            };
          })
          // {app.idr.mesh.peers.${id}.psk = psk;};
        specialisation = {
          secret.configuration.system.services = replicas (_: {
            idr.ldap = {
              clients.other.passwords = lib.mkForce [next];
              users.additional.passwordHashes = lib.mkForce [(hash (lib.head values))];
              users.alice.passwordHashes = map hash (values ++ [(lib.last values)]);
            };
          });
          overlap.configuration.system.services = replicas (_: {
            idr.ldap = {
              clients.reader.passwords = lib.mkForce [current next];
              users.alice = {
                passwordHashes = [(hash (lib.last values))];
                groups = ["staff"];
                mail = lib.mkForce "updated@example.com";
              };
            };
          });
          replace.configuration.system.services = replicas (_: {
            idr.ldap = {
              clients.reader.passwords = lib.mkForce [next];
              users = lib.mkForce {
                alice = builtins.removeAttrs team.alice ["initialPasswordHash"];
              };
            };
          });
        };
      };
      nodes.beta = {nodes, ...}: {
        system.services.app.imports = [nodes.alpha.system.services.directory.idr.ldap.clients.reader.module];
        environment.systemPackages = [pkgs.openldap];
        environment.etc."change.ldif".text = ''
          dn: uid=alice,ou=users,dc=example,dc=com
          changetype: modify
          replace: mail
          mail: forbidden@example.com
        '';
      };

      testScript =
        meshFixture.script
        + ''
          from urllib.parse import urlsplit

          setup_mesh()
          for unit in ("directory", "directory2"):
              alpha.wait_for_unit(unit + ".service")
              wait_registered(alpha, unit)
          base = "dc=example,dc=com"
          url = "ldap://${id}.mesh:1389"
          reader = f"-D cn=reader,ou=services,{base} -w reader-old"
          new_reader = reader.replace("reader-old", "reader-new")
          alice = f"-D uid=alice,ou=users,{base} -w directory-password"
          other = alice.replace("directory-password", "additional-password")
          guest = other.replace("uid=alice", "uid=guest")
          system = alpha.succeed("readlink -f /run/current-system").strip()

          def bind(credentials, server=url):
              return inside(f"ldapwhoami -x -o nettimeout=3 -H {server} {credentials}")

          def search(credentials, query, server=url):
              return beta.succeed(inside(f"ldapsearch -LLL -o ldif-wrap=no -x -H {server} {credentials} -b {base} {query}"))

          def servers():
              lookup = inside("getent ahostsv6 ${id}.mesh") + " | awk '/STREAM/ {print $1}'"
              beta.wait_until_succeeds(lookup + " | wc -l | grep -x 2", timeout=60)
              urls = [f"ldap://[{ip}]:1389" for ip in beta.succeed(lookup).split()]
              assert len(urls) == 2
              return urls

          def unusable():
              return [alpha.succeed(f"grep -v '^#' /run/ldap-{unit}/passwords.prom").strip() for unit in ("directory", "directory2")]

          def deploy(name):
              alpha.succeed(f"{system}/specialisation/{name}/bin/switch-to-configuration test", timeout=150)
              return servers()

          with subtest("two instances share a port, reachable only by a permitted peer"):
              for server in servers():
                  beta.wait_until_succeeds(bind(reader, server), timeout=60)
                  alpha.fail(inside(f"${pkgs.netcat-openbsd}/bin/nc -z -w 3 {urlsplit(server).hostname} 1389"))
              beta.fail(bind(reader, "ldap://192.168.1.1:1389"))
              beta.fail(bind(""))
              beta.fail(bind(new_reader))

          with subtest("reader sees team members, overrides, keys and groups without passwords"):
              directory = search(reader, "'(objectClass=inetOrgPerson)' '*' '+'")
              for expected in [
                  "uid: alice", "cn: Alice", "sn: Reader", "mail: alice@example.com",
                  "uidNumber: 1100", "gidNumber: 1101", "homeDirectory: /home/alice",
                  "uid: robert", "mail: robert@example.com", "uid: guest",
                  "sshPublicKey: ssh-ed25519", "agePublicKey: age1",
                  "memberOf: cn=developers,ou=groups,dc=example,dc=com",
              ]:
                  assert expected in directory, expected
              assert directory.count("dn: uid=") == 3
              assert "robot" not in directory and "userPassword" not in directory
              group = search(reader, "'(cn=developers)' uniqueMember")
              for uid in ("alice", "robert"):
                  assert f"uniqueMember: uid={uid},ou=users,{base}" in group

          with subtest("both team passwords work, users see only themselves and nobody can write"):
              for credentials in (alice, other, guest):
                  beta.succeed(bind(credentials))
              own = search(alice, "'(objectClass=inetOrgPerson)' uid userPassword")
              assert own.count("dn: uid=") == 1 and "uid: alice" in own and "userPassword" not in own
              compared = beta.fail(inside(f"ldapcompare -x -H {url} {alice} uid=robert,ou=users,{base} mail:robert@example.com 2>&1"))
              assert "Insufficient access (50)" in compared, compared
              for credentials in (reader, alice):
                  assert "(53)" in beta.fail(inside(f"ldapmodify -x -H {url} {credentials} -f /etc/change.ldif 2>&1"))
                  assert "(53)" in beta.fail(inside(f"ldappasswd -x -H {url} {credentials} -s invalid uid=alice,ou=users,{base} 2>&1"))

          with subtest("a secret without a password costs only the login through it"):
              assert unusable() == ["idr_ldap_unusable_passwords 2"] * 2
              journal = alpha.succeed("journalctl --unit=directory --output=cat")
              for account in ("password 3 of uid=alice,", "password 1 of cn=other,"):
                  assert account in journal
              assert "${truncated}" not in journal

          with subtest("a secret-only deployment replaces the runtime hash and the unusable passwords on both replicas"):
              for server in deploy("secret"):
                  beta.succeed(bind(guest.replace("additional-password", "directory-password"), server))
                  beta.succeed(bind(new_reader.replace("cn=reader", "cn=other"), server))
                  beta.fail(bind(guest, server))
              assert unusable() == ["idr_ldap_unusable_passwords 0"] * 2

          with subtest("rotate a reader with overlap, remove a team hash and change membership"):
              for server in deploy("overlap"):
                  for credentials in (reader, new_reader, other):
                      beta.succeed(bind(credentials, server))
                  beta.fail(bind(alice, server))
                  entry = search(reader, "'(uid=alice)' mail memberOf", server)
                  assert "mail: updated@example.com" in entry and "memberOf: cn=staff," in entry
                  assert "developers" not in entry

          with subtest("remove the old reader password and replace all users with a non-login entry"):
              for server in deploy("replace"):
                  beta.fail(bind(reader, server))
                  beta.fail(bind(other, server))
                  result = search(new_reader, "'(objectClass=inetOrgPerson)' uid", server)
                  assert "uid: alice" in result and result.count("dn: uid=") == 1
        '';
    });
  };
}
