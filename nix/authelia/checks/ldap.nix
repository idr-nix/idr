top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-ldap = pkgs.testers.runNixOSTest ({
      hostPkgs,
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) psk ingressId autheliaId;
      # Two generations of the same public test password, including each successor.
      reader = key: {
        inherit key;
        sopsFile = ./reader.enc.json;
        generate.password = {};
      };
      # Public test passwords: <uid>-ldap-password.
      user = uid: groups: hash: {
        firstName = uid;
        lastName = "Test";
        mail = "${uid}@example.test";
        passwordHashes = [{exec = "printf %s ${lib.escapeShellArg hash}";}];
        inherit groups;
      };
      initial = "$6$authelia-alice$i1Etx638sSARQFp5u0e/SORtKLkLbtChj6jB8ev.yxFdyRlvgUvM.DHAVEL/0hZZLC/qtVHiMtEYXobLN7xIc1";
      ldap =
        lib.modules.importApply ../../ldap/service-module.nix (top
          // {idr-lib = top.idr-lib // {team.alice.initialPasswordHash = initial;};});
      directory = {
        imports = [ldap];
        systemd.service = {
          requires = ["directory-volume.service"];
          after = ["directory-volume.service"];
        };
        idr.mesh.id = "cccccccccccc";
        idr.ldap = {
          domain = "example.test";
          passwordVolume = {
            mount = "/srv/ldap";
            user = "directory";
          };
          clients.authelia = {
            meshId = autheliaId;
            inherit psk;
            passwords = [(reader "reader")];
          };
          users = {
            alice = removeAttrs (user "alice" ["admins"] initial) ["passwordHashes"];
            bob = user "bob" ["staff"] "$6$authelia-bob$O9fUsb6/sl5VByeWzDQM3t.K.lEorx7F1Ei37QcU4Lt3xmk0aV9UBRyHfO0LIW/MOA/5H0Q3MpjkOCzgEHdoG/";
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-ldap";

      defaults = {
        sops.validateSopsFiles = false;
        users.groups.directory.gid = 15100;
        users.users.directory = {
          isSystemUser = true;
          group = "directory";
          uid = 15100;
        };
        # Both guests see the same block device. Only the elected guest mounts it.
        virtualisation.qemu.options = [
          "-drive file=/tmp/ldap-volume.raw,file.locking=off,format=raw,if=none,id=ldap,cache=none"
          "-device virtio-blk-pci,drive=ldap,serial=ldap,share-rw=on"
        ];
        systemd.services.directory-volume = {
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.util-linux}/bin/mount --mkdir /dev/disk/by-id/virtio-ldap /srv/ldap";
            ExecStop = "${pkgs.util-linux}/bin/umount /srv/ldap";
          };
        };
        specialisation.reset.configuration.system.services.directory.idr.ldap = {
          clients.authelia.passwords = lib.mkForce [(reader "promoted")];
          users.alice.initialPasswordHash = lib.mkForce "{CRYPT}$6$reset-alice$7ytEFFpLUAsOQ25mGCzSiqoEvPCQ43.Nz3EqHKWNPdlDmjdFYEvU6AnpDx.UFSuWRmDh12EDgL1h7Vmy6xrdK/";
        };
      };

      nodes = {
        alpha = {nodes, ...}: {
          system.services.directory = directory;
          virtualisation.memorySize = lib.mkForce 1536;
          system.services.ingress = autheliaFixture.ingress [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.whoami.idr.envoy.gateways.public.module
          ];
        };
        beta = {nodes, ...}: {
          environment.systemPackages = [pkgs.openldap];
          system.services.directory = directory;
          system.services.auth = {
            imports = [
              top.self.modules.service.authelia
              nodes.alpha.system.services.directory.idr.ldap.clients.authelia.module
              autheliaFixture.examples.ldap
            ];
            # An equivalent URL must enforce the same initial password change.
            idr.authelia.settings.authentication_backend.ldap.address = lib.mkForce "ldap://cccccccccccc.mesh";
            idr.mesh.id = autheliaId;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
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
          def ready():
              beta.wait_for_unit("auth.service")
              wait_registered(beta, "auth")
              wait_registered(beta, "whoami")
              portal_ready()

          import subprocess

          with open("/tmp/ldap-volume.raw", "xb") as image:
              image.truncate(128 * 1024 * 1024)
          subprocess.run(["${hostPkgs.e2fsprogs}/bin/mkfs.ext4", "-F", "/tmp/ldap-volume.raw"], check=True)

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          ready()

          url = "ldap://cccccccccccc.mesh:389"
          alice = "uid=alice,ou=users,dc=example,dc=test"
          bob = "uid=bob,ou=users,dc=example,dc=test"
          reader = "cn=authelia,ou=services,dc=example,dc=test"

          def ldap_ready():
              beta.wait_until_succeeds(inside(f"ldapwhoami -x -o nettimeout=3 -H {url} -D {bob} -w bob-ldap-password", "auth"), timeout=90)

          def bind(password):
              return inside(f"ldapwhoami -x -o nettimeout=3 -H {url} -D {reader} -w {password}", "auth")

          def change(old, new):
              return https("auth.example.test", "/api/firstfactor", "change",
                           data={"username": "alice", "password": old, "newPassword": new})[0]

          temporary = "alice-ldap-password"
          chosen = "My-strong-passphrase-5791!"
          with subtest("a temporary password grants no session until the user changes it"):
              for user, password, target, old in [(reader, "authelia-ldap-password", alice, temporary),
                                                  (bob, "bob-ldap-password", alice, temporary),
                                                  (bob, "bob-ldap-password", bob, "bob-ldap-password")]:
                  denied = beta.fail(inside(f"ldappasswd -x -H {url} -D {user} -w {password} -a {old} -s forbidden {target} 2>&1", "auth"))
                  assert "(53)" in denied or "(50)" in denied, denied
              assert login("initial", "alice", temporary)[0] == 428
              assert https("app.example.test", "/", "initial", options="--header 'Accept: application/json'")[0] == 401
              assert change(temporary, "x") == 428
              assert change(temporary, chosen) == 200
              assert login("retired", "alice", temporary)[0] == 401

          with subtest("the other machine takes over with the user's chosen password"):
              owner, standby = (alpha, beta) if alpha.execute("systemctl is-active directory.service")[0] == 0 else (beta, alpha)
              owner.succeed("systemctl stop idr-mesh-netns@directory.service")
              owner.wait_until_fails("mountpoint /srv/ldap")
              standby.wait_until_succeeds("systemctl is-active --quiet directory.service", timeout=100)
              ldap_ready()
              beta.succeed(bind("staged-reader"))
              beta.fail(bind("future-reader"))
              assert login("alice", "alice", chosen)[0] == 200
              status, _, body = https("app.example.test", "/", "alice")
              assert status == 200 and "Remote-User: alice" in body and "Remote-Groups: admins" in body, body

          with subtest("wrong passwords, other groups and the reader account itself do not get in"):
              assert login("mallory", "alice", "bob-ldap-password")[0] == 401
              assert login("bob", "bob", "bob-ldap-password")[0] == 200
              assert https("app.example.test", "/", "bob")[0] == 403
              assert login("reader", "authelia", "authelia-ldap-password")[0] == 401

          with subtest("while LDAP is down, nobody new gets in, and Authelia recovers by itself"):
              standby.succeed("systemctl stop idr-mesh-netns@directory.service")
              assert login("late", "alice", chosen)[0] != 200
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
              standby.succeed("systemctl start idr-mesh-netns@directory.service")
              standby.wait_until_succeeds("systemctl is-active --quiet directory.service", timeout=100)
              ready()
              assert login("late", "alice", chosen)[0] == 200
              assert https("app.example.test", "/", "late")[0] == 200
          with subtest("LDAP rotates its reader ahead of Authelia and resets a user's password"):
              standby.succeed("/run/current-system/specialisation/reset/bin/switch-to-configuration test", timeout=120)
              standby.wait_until_succeeds("systemctl is-active --quiet directory.service", timeout=100)
              ready()
              ldap_ready()
              for password in ("authelia-ldap-password", "staged-reader", "future-reader"):
                  beta.succeed(bind(password))
              assert login("old", "alice", chosen)[0] == 401
              assert login("reset", "alice", "reset-ldap-password")[0] == 428
        '';
    });
  };
}
