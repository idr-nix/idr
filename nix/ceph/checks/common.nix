# What the Ceph checks share: a cluster on three machines of the mesh's
# fixture, alpha, beta and gamma, whose keys are public test fixtures.
{
  top,
  lib,
}: rec {
  key = name: {
    sopsFile = ./fixtures/keys.enc.json;
    key = name;
    format = "json";
  };
  fsid = "5b1f0f2c-6c3e-4c0a-9a57-3f0c7d1e2a44";
  meshId = "c0c0c0c0c0c0";

  smallPool = {
    size = 2;
    pg_num = 8;
    pg_autoscale_mode = "off";
  };

  # Gateway checks use the monitors and OSDs without waiting for unrelated
  # filesystems, block images and their client's credentials to converge.
  gatewayCluster = changes:
    lib.recursiveUpdate {
      idr.mesh.id = meshId;
      idr.ceph = {
        settings.global = {
          inherit fsid;
          # Small machines, whose clocks differ.
          osd_memory_target = 939524096;
          mon_clock_drift_allowed = 30;
        };
        mons = ["a" "b" "c"];
        psk = key "psk";
        keys.mon = key "mon";
        keys.admin = key "admin";
        cluster = {
          auth = {
            "mgr.a".key = key "mgr-a";
            "mgr.b".key = key "mgr-b";
            "mds.a".key = key "mds-a";
            "osd.0".key = key "osd-0";
            "osd.1".key = key "osd-1";
            "osd.2".key = key "osd-2";
          };
          config.global.osd_pool_default_size = 2;
          config.mon.mon_warn_on_insecure_global_id_reclaim_allowed = false;
        };
      };
    }
    changes;

  # The full storage fixture used by the other cluster checks.
  cluster = changes:
    lib.recursiveUpdate (gatewayCluster {
      idr.ceph = {
        cluster = {
          pools = {
            data = {
              application.rados = {};
              properties = smallPool;
            };
            rbd = {
              application.rbd = {};
              properties = smallPool;
            };
            fs_meta.properties = smallPool;
            fs_data.properties = smallPool;
          };
          fs.shared = {
            metadata_pool = "fs_meta";
            data_pools = ["fs_data"];
          };
          rbd.rbd.images = {
            disk.size = "128M";
            raw.size = "64M";
          };
        };
        clients.app = {
          meshId = "a1a1a1a1a1a1";
          psk = key "client-psk";

          key = key "client-app";
          caps = {
            mon = "allow r, profile rbd";
            osd = "allow rw pool=data, profile rbd pool=rbd, allow rw tag cephfs data=shared";
            mds = "allow rwp fsname=shared";
          };
        };
      };
    })
    changes;

  # Keep both OSDs on alpha so that losing a singleton candidate tests
  # the RBD lock independently of monitor and OSD failover.
  rbdFixture = let
    fixture = (cluster {}).idr.ceph;
    declaration = {
      idr.mesh.id = meshId;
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
  in {
    clientId = declaration.idr.ceph.clients.app.meshId;
    ceph = service declaration {
      mon.a = {};
      mgr.a = {};
      osd."0".device = "/dev/vdb";
      osd."1".device = "/dev/vdc";
    };
  };

  # Each machine's daemons.
  daemons = {
    alpha = {
      mon.a = {};
      mgr.a = {};
      mds.a = {};
      osd."0".device = "/dev/vdb";
    };
    beta = {
      mon.b = {};
      mgr.b = {};
      osd."1".device = "/dev/vdb";
    };
    gamma = {
      mon.c = {};
      osd."2".device = "/dev/vdb";
    };
  };

  # The cluster's service on a machine.
  service = declaration: local: {
    imports = [top.self.modules.service.ceph declaration manual];
    idr.ceph.daemons = local;
  };

  # As in the mesh's checks, services start once the fixture's etcd takes
  # their machines' users.
  manual.systemd.service.wantedBy = lib.mkOverride 900 [];

  # What every machine of a check has, and the mesh's fixture lacks for gamma.
  machine = name: {pkgs, ...}: {
    virtualisation.memorySize = lib.mkForce 3072;
    # The kernel's client takes the cluster's keys since Linux 7.0.
    boot.kernelPackages = lib.mkDefault pkgs.linuxPackages_latest;
    virtualisation.emptyDiskImages = [2048 2048];
    environment.systemPackages = [pkgs.ceph pkgs.cryptsetup pkgs.acl pkgs.attr top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-ceph-admin];
    idr.mesh = lib.mkIf (name == "gamma") {
      publicAddresses = ["192.168.1.3"];
      etcd.main = {
        username = "mesh-gamma";
        password = key "mesh-gamma";
      };
    };
  };

  # The administrator's `ceph`, for a check's script.
  tools = ''
    # A command that was asked before the monitors had a quorum may wait long
    # for them: it is given up and asked again.
    admin = "timeout 30 idr-ceph ceph ceph "
    # Without a warning.
    healthy = admin + "health --format json | jq -e '.checks | keys == []'"

    # A service of the mesh that uses the cluster runs. If it does not, what
    # the mesh has for it on the machine is told: its peers and the values
    # that it was given.
    def mesh_state(machine, service):
        # Each on its own: the shell ends at a command that fails.
        for question in [
            f"cat /run/idr-mesh-agent/peers/{service}.json",
            f"find /var/lib/idr-mesh/shared/{service} -ls",
            "ls -l /run/idr-mesh-agent/peers /run/idr-mesh-agent/registered /run/idr-mesh-netd",
            # What the agent and its programs wait for, and its connections.
            "ps -o pid,ppid,stat,etime,wchan:24,args --ppid $(systemctl show -P MainPID idr-mesh-agent)",
            "ps -Lo pid,tid,stat,etime,wchan:24,comm -p $(systemctl show -P MainPID idr-mesh-agent)",
            "ss -tnp | grep -i mesh",
            # Whether another look of the agent at its workloads helps.
            "touch /run/idr-mesh-netd/x.json; mv /run/idr-mesh-netd/x.json /run/idr-mesh-netd/y.json; rm /run/idr-mesh-netd/y.json; sleep 5; ls -l /run/idr-mesh-agent/peers",
            f"systemctl status '{service}*' --no-pager -l | head -n 80",
            "journalctl --no-pager -u idr-mesh-agent -u idr-mesh-netd -u idr-etcd-proxy-main | tail -n 300",
        ]:
            print(machine.execute(question)[1])

    def started(machine, service, timeout=180):
        try:
            # Its start may fail and be repeated while the cluster forms.
            machine.wait_until_succeeds(f"systemctl is-active {service}.service", timeout=timeout)
        except Exception:
            mesh_state(machine, service)
            raise
  '';

  # The same, and what the checks do on all three machines.
  script =
    tools
    + ''

      def switch(specialisation, machines=None):
          # On every machine at once, as a deployment reaches them.
          targets = machines or [alpha, beta, gamma]
          unit = f"switch-{specialisation}"
          for machine in targets:
              machine.succeed(f"systemd-run --unit={unit} /run/booted-system/specialisation/{specialisation}/bin/switch-to-configuration test")
          for machine in targets:
              machine.wait_until_succeeds(f"systemctl show {unit}.service --property=ActiveState --value | grep -Eq '^(inactive|failed)$'", timeout=180)
              machine.succeed(f"test \"$(systemctl show {unit}.service --property=Result --value)\" = success")

      def form_cluster(*others):
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          for machine in [alpha, beta, gamma]:
              machine.succeed("systemctl start --no-block ceph.service")
          for machine, service in others:
              machine.succeed(f"systemctl start --no-block {service}.service")
          for machine in [alpha, beta, gamma]:
              machine.wait_for_unit("ceph.service", timeout=180)
              # The mesh has registered the workload, which then has its address.
              try:
                  machine.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/ceph", timeout=120)
              except Exception:
                  mesh_state(machine, "ceph")
                  raise
          alpha.wait_until_succeeds(admin + "quorum_status --format json | jq -e '.quorum_names | length == 3'", timeout=180)
          alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=240)
    '';
}
