top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.forgejo-ha = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      common = import ../../ceph/checks/common.nix {inherit top lib;};
      id = "777777777777";
      database = {
        imports = [postgresqlFixture.orders];
        idr.postgresql.clients.forge = {
          meshId = id;
          inherit (postgresqlFixture) psk;
        };
      };
      candidate = name: {
        users.groups.forge.gid = 15102;
        users.users.forge = {
          isSystemUser = true;
          uid = 15102;
          group = "forge";
        };
        system.services.forge = {config, ...}: {
          imports = [top.self.modules.service.forgejo nodes.alpha.system.services.orders.idr.postgresql.clients.forge.module];
          idr.mesh.id = id;
          idr.postgresql-client.forge.replicas.enable = true;
          idr.secrets."initial-${name}".exec = "printf %s 'fixture-password-4821'";
          services.storage = {
            imports = [nodes.alpha.system.services.ceph.idr.ceph.clients.app.module];
            idr.mesh.id = common.rbdFixture.clientId;
          };
          idr.forgejo = {
            postgresqlClient = "forge";
            ha = {
              user = "forge";
              client = "app";
              image = "rbd/disk";
            };
            settings.server.START_SSH_SERVER = true;
            users.builder = {
              settings.email = "builder@example.test";
              password = config.idr.secrets."initial-${name}";
            };
            organizations.acme.repositories.site = {
              settings.private = true;
              actions.variables.CHANNEL = "stable";
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "forgejo-ha";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
        imports = [(common.machine name)] ++ lib.optional (name != "alpha") (candidate name);
        virtualisation.memorySize = lib.mkOverride 40 4096;
        environment.systemPackages = [pkgs.git pkgs.openssh];
        virtualisation.cores = lib.mkIf (name == "alpha") (lib.mkForce 4);
        system.services.ceph = lib.mkIf (name == "alpha") common.rbdFixture.ceph;
        system.services.orders = lib.mkIf (name != "gamma") database;
      });
      testScript =
        meshFixture.script
        + postgresqlFixture.script
        + ''
          start_all()
          alpha.wait_for_unit("orders-store.service")
          alpha.succeed("systemctl start ceph")
          mounted = "mountpoint -q /srv/forgejo-forge"
          ready = mounted + " && grep -q '^idr_forgejo_apply_failing 0' /run/forgejo-forge/apply.prom"
          def active():
              return [m for m in (beta,gamma) if m.execute(ready)[0] == 0]
          def git(machine, command):
              return machine.succeed('AUTH="Authorization: token $(cat /srv/forgejo-forge/data/admin.token)" ' + 'nsenter --target "$(systemctl show forge.service --property=MainPID --value)" --net -- git --config-env=http.extraHeader=AUTH ' + command)
          def hostkey(machine):
              return machine.succeed(inside("ssh-keyscan -p 2222 -t rsa 127.0.0.1", "forge")).strip()
          retry(lambda _: len(active()) == 1, 220)
          owner, = active()
          other = gamma if owner == beta else beta
          other.fail(mounted)
          key = hostkey(owner)
          assert key
          url = "http://127.0.0.1:3000/acme/site.git"
          owner.succeed("git init -b main /var/tmp/forgejo-ha-site; git -C /var/tmp/forgejo-ha-site -c user.name=test -c user.email=test@example.test commit --allow-empty -m before")
          git(owner, f"-C /var/tmp/forgejo-ha-site push {url} main")
          head = git(owner, f"ls-remote {url} refs/heads/main")
          assert "refs/heads/main" in head
          with subtest("a lagging replica still matches the declared variable"):
              owner.wait_until_succeeds(client("forge") + " -p 5433 -c 'SELECT pg_is_in_recovery()' | grep -Fx t", timeout=60)
              # Discard any reader connections opened before a standby was available.
              owner.succeed("systemctl restart forge")
              owner.wait_until_succeeds(ready, timeout=60)
              def channel(args=""):
                  request = f"curl -fsS -H @- {args} http://127.0.0.1:3000/api/v1/repos/acme/site/actions/variables/CHANNEL"
                  return owner.succeed('echo "Authorization: token $(cat /srv/forgejo-forge/data/admin.token)" | ' + inside(request, "forge"))
              primary = "-H 'X-Forgejo-Read-Primary: true'"
              standby = beta if leads(alpha) else alpha
              startup = query(standby, "SELECT pid FROM pg_stat_activity WHERE backend_type = 'startup'")
              standby.succeed(f"kill -STOP {startup}")
              try:
                  channel("""-X PUT --json '{"value":"drift"}'""")
                  assert json.loads(channel())["data"] == "stable"
                  assert json.loads(channel(primary))["data"] == "drift"
                  owner.succeed("systemctl restart forge")
                  owner.wait_until_succeeds(ready, timeout=60)
                  assert json.loads(channel(primary))["data"] == "stable"
              finally:
                  standby.succeed(f"kill -CONT {startup}")
          owner.crash()
          other.wait_until_succeeds(ready,timeout=110)
          assert hostkey(other) == key
          assert git(other, f"ls-remote {url} refs/heads/main") == head
          git(other, f"clone -b main {url} /var/tmp/forgejo-ha-site")
          other.succeed("git -C /var/tmp/forgejo-ha-site -c user.name=test -c user.email=test@example.test commit --allow-empty -m after")
          git(other, "-C /var/tmp/forgejo-ha-site push origin main")
          owner.start()
          owner.wait_for_unit("idr-mesh-netns@forge.service")
          owner.fail(mounted)
          assert git(other, f"ls-remote {url} refs/heads/main") != head
        '';
    });
  };
}
