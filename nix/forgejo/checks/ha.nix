top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.forgejo-ha = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      common = import ../../ceph/checks/common.nix {inherit top lib;};
      # Keep storage on alpha so that losing either forge candidate tests
      # the RBD lock independently of monitor and OSD failover.
      fixture = (common.cluster {}).idr.ceph;
      declaration = {
        idr.mesh.id = common.meshId;
        idr.ceph = {
          inherit (fixture) keys psk clients;
          mons = ["a"];
          settings.global = fixture.settings.global // {osd_crush_chooseleaf_type = 0;};
          # The two virtual HDDs share a backing disk. Use their fixture
          # capacity instead of measuring them against one another at boot.
          settings.osd.osd_mclock_max_capacity_iops_hdd = 1000;
          cluster = {
            # Keep the manager modules that Ceph starts with.
            mgr.modules = ["iostat" "nfs" "nvmeof"];
            inherit (fixture.cluster) config;
            auth = lib.getAttrs ["osd.0" "osd.1" "mgr.a"] fixture.cluster.auth;
            pools.rbd = fixture.cluster.pools.rbd;
            rbd.rbd.images.disk.size = "256M";
          };
        };
      };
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
            idr.mesh.id = declaration.idr.ceph.clients.app.meshId;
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
            organizations.acme.repositories.site.settings.private = true;
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "forgejo-ha";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {config, ...}: {
        imports = [(common.machine name)] ++ lib.optional (name != "alpha") (candidate name);
        virtualisation.memorySize = lib.mkOverride 40 4096;
        environment.systemPackages = [pkgs.git pkgs.openssh];
        virtualisation.cores = lib.mkIf (name == "alpha") (lib.mkForce 4);
        system.services.ceph = lib.mkIf (name == "alpha") (common.service declaration {
          mon.a = {};
          mgr.a = {};
          osd."0".device = "/dev/vdb";
          osd."1".device = "/dev/vdc";
        });
        system.services.orders = lib.mkIf (name != "gamma") database;
        idr.etcd.clusters.main.rbac = lib.mkIf (name == "alpha") config.system.services.orders.idr.postgresql.etcd.rbac;
      });
      testScript =
        meshFixture.script
        + ''
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          # The namespace can trigger Ceph's proposal before its unit is active.
          alpha.succeed("systemctl start ceph", "systemctl restart idr-mesh-declare@ceph")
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
