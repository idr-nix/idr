# All of a cluster's machines are off, and start again: the cluster forms
# from what its monitors and OSDs kept, with its data.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    mixed =
      lib.updateManyAttrsByPath [
        {
          path = ["idr" "ceph" "cluster" "auth"];
          update = auth: removeAttrs auth ["osd.1" "osd.2"];
        }
      ] (common.cluster {
        idr.ceph.cluster.auth = {
          "client.bootstrap-osd".key = common.key "osd-3";
          "mgr.c".key = common.key "mgr-c";
          "mds.b".key = common.key "mds-b";
        };
      });
    disk.autoOsd.data.device = "/dev/vdb";
  in {
    checks.ceph-recovery = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-recovery";

      nodes =
        lib.mapAttrs (name: local: {
          config,
          pkgs,
          ...
        }: {
          imports = [(common.machine name)];
          system.services.ceph = common.service mixed (
            {
              autoControl = true;
              autoMds = ["a" "b"];
            }
            // lib.optionalAttrs (name == "alpha") {inherit (local) osd;}
            // lib.optionalAttrs (name == "gamma") disk
          );
          specialisation = lib.genAttrs ["a" "b"] (id: {
            configuration.system.services.ceph.idr.ceph.daemons.autoMds = lib.mkForce [id];
          });
          # An independent storage-only instance on the same mesh.
          system.services.storage = lib.mkIf (name == "beta") (common.service mixed disk);
          system.services.store = lib.mkIf (name == "gamma") {
            imports = [top.self.modules.service.mesh config.system.services.ceph.idr.ceph.clients.app.module common.manual];
            idr.mesh.id = mixed.idr.ceph.clients.app.meshId;
            idr.ceph-client.app.mounts."/mnt/shared".fs = "shared";
            process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
            systemd.service.serviceConfig.DynamicUser = true;
          };
        })
        common.daemons;

      testScript =
        common.script
        + ''
          import json
          machines = [alpha, beta, gamma]

          def disks():
              return alpha.succeed(admin + "osd dump --format json | jq -c '[.osds[] | {osd, uuid}]'")

          def control_ids():
              result = {}
              for machine in machines:
                  member = machine.succeed("cd /var/lib/private/idr-ceph-ceph/mon && echo *").strip()
                  machine.succeed(f"test -d /var/lib/private/idr-ceph-ceph/mgr/{member}")
                  result[machine.name] = member
              assert sorted(result.values()) == ["a", "b", "c"], result
              return result

          def metadata_servers():
              state = """select(.standbys | length == 1)
                  | [.filesystems[0].mdsmap.info[] | select(.state == "up:active") | .name] + [.standbys[0].name]
                  | select(sort == ["a", "b"])"""
              return json.loads(alpha.wait_until_succeeds(admin + f"fs dump --format json | jq -ce '{state}'", timeout=90))

          form_cluster((beta, "storage"))
          alpha.wait_until_succeeds(admin + "mgr dump --format json | jq -e '([.active_name] + [.standbys[].name] | sort) == [\"a\", \"b\", \"c\"]'", timeout=120)
          placement = control_ids()
          owners = {placement[m.name]: m for m in machines}
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)
          alpha.wait_until_succeeds("idr-ceph ceph rados --pool data put kept /etc/hostname", timeout=180)
          alpha.wait_until_succeeds(healthy, timeout=240)
          monitors = alpha.succeed(admin + "mon dump --format json | jq -c '[.mons[] | {name, addr: .public_addr}]'")
          before = disks()
          with subtest("the control IDs place the metadata servers and a deployment removes only the standby"):
              active, standby = metadata_servers()
              for machine in machines:
                  for member in (active, standby):
                      running = machine.execute(f"systemctl is-active --quiet ceph-auto-mds-{member}")[0] == 0
                      assert running == (owners[member] == machine)
              invocation = f"systemctl show ceph-auto-mds-{active} -P InvocationID"
              original = owners[active].succeed(invocation)
              switch(active)
              alpha.wait_until_succeeds(admin + "fs dump --format json | jq -e '.standbys | length == 0'", timeout=60)
              assert owners[active].succeed(invocation) == original

          with subtest("the same slot on two machines has distinct identities and CRUSH hosts"):
              tree = json.loads(alpha.succeed(admin + "osd tree --format json"))["nodes"]
              hosts = {n["name"]: n["children"] for n in tree if n["type"] == "host"}
              for machine, service in [(beta, "storage"), (gamma, "ceph")]:
                  host = json.loads(machine.succeed(f"cat /var/lib/idr-mesh-names/{service}.json"))["state"]
                  number = int(machine.succeed(f"cat /var/lib/private/idr-ceph-{service}/osd/auto-data/whoami"))
                  assert number != 0 and hosts[host] == [number], hosts

          with subtest("the cluster starts again after all of its machines were off"):
              for machine in machines:
                  machine.shutdown()
              form_cluster((beta, "storage"))
              assert control_ids() == placement
              alpha.wait_until_succeeds(healthy, timeout=240)
              alpha.succeed("idr-ceph ceph rados --pool data get kept - | grep alpha")
              alpha.succeed(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'")
              # The monitors are those of before, at their addresses, and
              # nothing was made anew.
              assert alpha.succeed(admin + "mon dump --format json | jq -c '[.mons[] | {name, addr: .public_addr}]'") == monitors
              assert disks() == before
              alpha.succeed(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1 and .in == 1)] | length == 3'")
              # No monitor's store and no OSD was made since the machines started.
              for machine in machines:
                  machine.fail("journalctl --boot --no-pager | grep -F -e 'Made the store of mon.' -e 'Made osd.'")

          with subtest("the restored standby takes over a mounted filesystem"):
              active, standby = metadata_servers()
              gamma.succeed("systemctl start --no-block store.service")
              started(gamma, "store")
              gamma.succeed("findmnt /mnt/shared", "echo kept > /mnt/shared/before && sync")
              owners[active].succeed(f"systemctl stop ceph-auto-mds-{active}")
              alpha.wait_until_succeeds(admin + f"""fs dump --format json | jq -e '.filesystems[0].mdsmap.info[] | select(.name == "{standby}" and .state == "up:active")'""", timeout=90)
              gamma.succeed("mv /mnt/shared/before /mnt/shared/after && grep -x kept /mnt/shared/after", timeout=60)
              owners[active].succeed(f"systemctl start ceph-auto-mds-{active}")
              assert metadata_servers() == [standby, active]

          with subtest("a running monitor and automatic OSD move to a new mesh address"):
              member = placement[gamma.name]
              old = gamma.succeed("systemctl show ceph-mon-auto -P InvocationID").strip()
              gamma.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/ceph/instance-id", "systemctl start idr-mesh-agent")
              gamma.wait_until_succeeds(f"test $(systemctl show ceph-mon-auto -P InvocationID) != {old}", timeout=60)
              address = gamma.succeed("ip -n idr-mesh-ceph -j -6 addr show dev idr-mesh scope global | jq -r '.[0].addr_info[] | select(.prefixlen == 128) | .local'").strip()
              assert address and address not in monitors
              alpha.wait_until_succeeds(admin + f"mon dump --format json | jq -er '.mons[] | select(.name == \"{member}\") | .public_addr' | grep -F '{address}'", timeout=90)
              alpha.wait_until_succeeds(admin + "quorum_status --format json | jq -e '.quorum_names | length == 3'", timeout=120)
              alpha.wait_until_succeeds(healthy, timeout=120)
              metadata_servers()
              gamma.succeed("mv /mnt/shared/after /mnt/shared/moved && grep -x kept /mnt/shared/moved", timeout=60)
              assert disks() == before
              alpha.succeed("idr-ceph ceph rados --pool data get kept - | grep alpha")
        '';
    };
  };
}
