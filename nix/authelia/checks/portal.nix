# A single instance with users declared one by one and SQLite, its portal on
# the ingress, and an application that the ingress protects with it: logins,
# groups, a second factor, forged headers, Authelia's outages, a changed
# password, a broken users file, and a reboot that keeps only its data
# directory.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-portal = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures file psk ingressId autheliaId hosts;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-portal";

      nodes = {
        alpha = {nodes, ...}: {
          system.services.ingress = autheliaFixture.ingressWithGlobalAuthz [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.whoami.idr.envoy.gateways.public.module
          ];
        };
        beta = {
          system.services.auth = {
            imports = [top.self.modules.service.authelia autheliaFixture.examples.file];
            idr.dataDirs.default.path = "/data/authelia";
            idr.dataDirs.default.requiredMount = "/data";
            idr.mesh.id = autheliaId;
            # A peer whose connections it refuses.
            idr.mesh.peers."555555555555".psk = psk;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
          };
          system.services.whoami = {
            imports = [autheliaFixture.whoami];
            idr.mesh.id = "555555555555";
            idr.mesh.peers.${autheliaId}.psk = psk;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
          };
          # Deployments: one changes bob's password, one the storage key too, and
          # one breaks the users file.
          specialisation = let
            rotated.system.services.auth.idr.authelia.users.bob.password = lib.mkForce (file "bob-hash-rotated");
            rekeyed = {
              imports = [rotated];
              system.services.auth.idr.authelia.secrets."storage.encryption_key" = lib.mkForce (file "storage-key-rotated");
            };
          in {
            rotated.configuration = rotated;
            rekeyed.configuration = rekeyed;
            broken.configuration = {
              imports = [rekeyed];
              system.services.auth.idr.authelia = {
                users = lib.mkForce {};
                usersFile = {
                  exec = "printf 'users: [unclosed'";
                  secrets = {};
                };
              };
            };
          };
          # The root file system lasts until the next boot only, as with idr's
          # impermanence. Authelia's data directory is on a file system of its own.
          virtualisation.diskImage = null;
          virtualisation.emptyDiskImages = [
            {
              size = 256;
              driveConfig.deviceExtraOpts.serial = "authelia";
            }
          ];
          virtualisation.fileSystems."/data" = {
            device = "/dev/disk/by-id/virtio-authelia";
            fsType = "ext4";
            autoFormat = true;
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          import re, time

          def ready():
              beta.wait_for_unit("auth.service")
              beta.wait_for_unit("whoami.service")
              wait_registered(beta, "auth")
              wait_registered(beta, "whoami")
              portal_ready()

          def invocation():
              return beta.succeed("systemctl show auth.service --property=InvocationID --value").strip()

          def notification():
              return beta.succeed("cat /var/lib/private/authelia-auth/notification.txt")

          # Authelia takes each code once, and those of the time steps next
          # to the current one too.
          used = set()

          def totp(secret):
              while True:
                  for offset in [0, 30]:
                      code = beta.succeed(f"oathtool --totp --base32 --now='now + {offset} seconds' {secret}").strip()
                      if code not in used:
                          used.add(code)
                          return code
                  time.sleep(5)

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          ready()

          with subtest("Authelia runs as its own user in its mesh namespace, with its secrets as credentials"):
              pid = beta.succeed("systemctl show auth.service --property=MainPID --value").strip()
              namespace = beta.succeed(f"readlink /proc/{pid}/ns/net").strip()
              assert namespace != beta.succeed("readlink /proc/self/ns/net").strip(), namespace
              beta.succeed(f"test $(stat -c %U /proc/{pid}) = authelia-auth")
              # The listener is on the mesh, not on the host.
              beta.fail("curl --silent --max-time 2 http://[${hosts.beta}]:9091/api/health")
              beta.succeed(inside("curl --fail --silent http://[::1]:9091/api/health", "auth"))
              # No secret is in the configuration, the unit or the command line.
              config = beta.succeed(f"cat $(tr '\\0' ' ' < /proc/{pid}/cmdline | awk '{{print $3}}')")
              unit = beta.succeed("systemctl cat auth.service")
              for name in ["storage-key"]:
                  value = beta.succeed(f"cat ${fixtures}/{name}")
                  assert value not in config and value not in unit, name
              assert "argon2" not in config and "argon2" not in unit
              beta.succeed("test $(stat -c %a /var/lib/private/authelia-auth) = 700")

          with subtest("a peer that the portal does not list in inbound cannot reach it"):
              # whoami is a peer of Authelia's, without a port to reach.
              beta.fail(inside("curl --silent --max-time 3 http://${autheliaId}.mesh:9091/api/health", "whoami"))
              alpha.succeed(inside("curl --fail --silent --max-time 3 http://${autheliaId}.mesh:9091/api/health", "ingress"))

          with subtest("the application asks for a login and refuses wrong passwords"):
              status, headers, _ = https("app.example.test", "/", options="--header 'Accept: text/html'")
              assert status == 302, (status, headers)
              assert "location: https://auth.example.test/?rd=https%3a%2f%2fapp.example.test%2f" in headers, headers
              status, _, _ = https("app.example.test", "/", options="--header 'Accept: application/json'")
              assert status == 401, status
              status, _, _ = login("mallory", "alice", "wrong-password")
              assert status == 401, status
              # The portal itself needs no login.
              status, headers, _ = https("auth.example.test", "/")
              assert status == 200 and "content-type: text/html" in headers, (status, headers)

          with subtest("a user of an allowed group gets in, with Authelia's identity headers only"):
              status, headers, _ = login("alice", "alice", "alice-password")
              assert status == 200, status
              assert "set-cookie: authelia_session=" in headers and "domain=example.test" in headers and "secure" in headers, headers
              status, headers, body = https("app.example.test", "/", "alice", options="--header 'Remote-User: mallory' --header 'Remote-Groups: admins,staff'")
              assert status == 200, (status, body)
              assert "Remote-User: alice" in body and "mallory" not in body, body
              assert "Remote-Groups: admins" in body and "staff" not in body, body
              # An unknown session cookie: the redirect to the portal brings
              # Authelia's new cookie to the browser.
              beta.succeed("printf '.example.test\\tTRUE\\t/\\tTRUE\\t0\\tauthelia_session\\tunknown-session-0123456789abcdef\\n' > /tmp/stale")
              status, headers, _ = https("app.example.test", "/", "stale", options="--header 'Accept: text/html'")
              assert status == 302 and "set-cookie: authelia_session=" in headers and "location: https://auth.example.test/" in headers, (status, headers)

          with subtest("a forged identity does not pass where no login is needed"):
              status, _, body = https("app.example.test", "/public", options="--header 'Remote-User: mallory' --header 'Remote-Email: mallory@example.test'")
              assert status == 200, status
              assert "mallory" not in body.lower() and "Remote-User" not in body, body
              # Nor in another spelling, which applications may read as the same.
              assert https("app.example.test", "/public", options="--header 'Remote_User: mallory'")[0] == 400

          with subtest("Authelia decides on the path that the application gets"):
              assert https("app.example.test", "/public?view=summary", options="--header 'Accept: application/json'")[0] == 401
              status, _, _ = https("app.example.test", "/public/%2e%2e/admin", options="--path-as-is --header 'Accept: application/json'")
              assert status == 401, status
              status, _, body = https("app.example.test", "/admin/%2e%2e/public/x", options="--path-as-is")
              assert status == 200 and "GET /public/x " in body, (status, body)

          with subtest("users outside the allowed groups are refused"):
              status, _, _ = login("carol", "carol", "carol-password")
              assert status == 200, status
              status, _, _ = https("app.example.test", "/", "carol")
              assert status == 403, status
              status, _, _ = login("bob", "bob", "bob-password")
              assert status == 200, status
              assert https("app.example.test", "/", "bob")[0] == 200
              # The admin pages are for admins, whatever the second factor.
              assert https("app.example.test", "/admin", "bob")[0] == 403
              # Also with a newline that Authelia sees decoded.
              assert https("app.example.test", "/admin/users%0a", "bob", options="--path-as-is")[0] != 200

          with subtest("the admin pages need a second factor, which Authelia keeps"):
              status, headers, _ = https("app.example.test", "/admin", "alice", options="--header 'Accept: text/html'")
              assert status == 302, status
              # Registering a device needs a code from the notifier, sent for
              # the client's address, which the ingress tells and the client cannot.
              status, _, _ = https("auth.example.test", "/api/user/session/elevation", "alice", data={},
                                   options="--header 'X-Forwarded-For: 203.0.113.66'")
              assert status == 200, status
              mail = notification()
              assert "${hosts.beta}" in mail and "203.0.113.66" not in mail, mail
              found = re.search(r"-{40}\s+(\S+)\s+-{40}", mail)
              assert found, mail
              code = found.group(1)
              status, _, _ = https("auth.example.test", "/api/user/session/elevation", "alice", data={"otc": code}, options="--request PUT")
              assert status == 200, status
              status, _, body = https("auth.example.test", "/api/secondfactor/totp/register", "alice", data={"algorithm": "SHA1", "length": 6, "period": 30}, options="--request PUT")
              assert status == 200, (status, body)
              secret = json.loads(body)["data"]["base32_secret"]
              status, _, body = https("auth.example.test", "/api/secondfactor/totp/register", "alice", data={"token": totp(secret)})
              assert status == 200, (status, body)
              # A wrong code does not do.
              status, _, _ = https("auth.example.test", "/api/secondfactor/totp", "alice", data={"token": "000000"})
              assert status != 200
              assert https("app.example.test", "/admin", "alice")[0] != 200
              status, _, _ = https("auth.example.test", "/api/secondfactor/totp", "alice", data={"token": totp(secret)})
              assert status == 200, status
              assert https("app.example.test", "/admin", "alice")[0] == 200

          with subtest("without Authelia, the application stays closed"):
              beta.succeed("systemctl stop auth.service")
              status, _, body = https("app.example.test", "/", "alice")
              assert status == 503 and "Remote-User" not in body, (status, body)
              assert https("app.example.test", "/public")[0] == 503
              beta.succeed("systemctl start auth.service")
              ready()
              # Sessions were in memory; the second factor is in the database.
              assert https("app.example.test", "/", "alice", options="--header 'Accept: application/json'")[0] == 401
              assert login("alice", "alice", "alice-password")[0] == 200
              assert https("auth.example.test", "/api/secondfactor/totp", "alice", data={"token": totp(secret)})[0] == 200
              assert https("app.example.test", "/admin", "alice")[0] == 200

          with subtest("after a reboot, only the data directory remains, and with it the second factor"):
              beta.shutdown()
              beta.start()
              beta.wait_for_unit("multi-user.target")
              beta.fail("test -e /tmp/alice")
              beta.succeed("findmnt --noheadings --mountpoint /var/lib/private/authelia-auth")
              beta.succeed("test $(stat -c %a /var/lib/private) = 700 && test $(stat -c %U:%a /data/authelia) = root:700")
              ready()
              assert login("alice", "alice", "alice-password")[0] == 200
              assert https("app.example.test", "/admin", "alice", options="--header 'Accept: text/html'")[0] == 302
              assert https("auth.example.test", "/api/secondfactor/totp", "alice", data={"token": totp(secret)})[0] == 200
              assert https("app.example.test", "/admin", "alice")[0] == 200

          with subtest("a deployment that changes a password hash restarts Authelia with it"):
              before = invocation()
              beta.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
              beta.wait_until_succeeds(f"test $(systemctl show auth.service --property=InvocationID --value) != {before}", timeout=60)
              ready()
              assert login("bob", "bob", "bob-password")[0] == 401
              assert login("bob", "bob", "bob-new-password")[0] == 200

          with subtest("a new storage key needs the database encrypted with it first"):
              # As the README says: stop, change the key as the instance's user, deploy.
              beta.succeed("systemctl stop auth.service")
              authelia = beta.succeed("systemctl cat auth.service | grep --only-matching '/nix/store/[^ ]*/bin/authelia' | head -1").strip()
              key = beta.succeed("systemctl cat auth.service | sed --quiet 's/^LoadCredential=authelia-storage-encryption-key://p' | head -1").strip()
              # The current key as a credential. The README has the new one typed
              # at the prompt, which flushes what a pipe sends it; here it is
              # given on the command line.
              output = beta.succeed(
                  "systemd-run --pipe --wait --collect --unit=auth-rekey --description='Authelia storage key change'"
                  + " --property=DynamicUser=yes --property=User=authelia-auth --property=StateDirectory=authelia-auth"
                  + " --property=RequiresMountsFor=/var/lib/private/authelia-auth"
                  + f" --property=LoadCredential=current:{key}"
                  + " --setenv=AUTHELIA_STORAGE_ENCRYPTION_KEY_FILE=/run/credentials/auth-rekey.service/current"
                  + f" {authelia} storage encryption change-key --sqlite.path /var/lib/authelia-auth/db.sqlite3"
                  + " --new-encryption-key $(cat ${fixtures}/storage-key-rotated)"
              )
              assert "Completed the encryption key change" in output, output
              beta.succeed("/run/booted-system/specialisation/rekeyed/bin/switch-to-configuration test")
              beta.succeed("systemctl start auth.service")
              ready()
              assert login("alice", "alice", "alice-password")[0] == 200
              assert https("auth.example.test", "/api/secondfactor/totp", "alice", data={"token": totp(secret)})[0] == 200
              assert https("app.example.test", "/admin", "alice")[0] == 200

          with subtest("a broken users file stops Authelia visibly, and the application stays closed"):
              before = invocation()
              # The deployment reports the failed unit when its start has
              # already failed by the end of the switch.
              beta.execute("/run/booted-system/specialisation/broken/bin/switch-to-configuration test")
              beta.wait_until_succeeds(f"test $(systemctl show auth.service --property=InvocationID --value) != {before}", timeout=60)
              beta.wait_until_succeeds("systemctl show auth.service --property=NRestarts --value | grep -qv '^0$'", timeout=60)
              beta.fail("systemctl is-active auth.service")
              assert https("app.example.test", "/", "bob")[0] == 503
              assert "unclosed" not in journal(beta, "auth.service")
              beta.succeed("/run/booted-system/specialisation/rekeyed/bin/switch-to-configuration test")
              beta.wait_until_succeeds("systemctl is-active auth.service", timeout=60)
              ready()
              assert login("bob", "bob", "bob-new-password")[0] == 200
              beta.succeed("test -s /data/authelia/data/db.sqlite3")
        '';
    });
  };
}
