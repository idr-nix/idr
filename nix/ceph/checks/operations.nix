# Changes to a running cluster, deployed to all of its machines at once: its
# daemons restart one at a time while a client keeps writing, keys are
# rotated, and an encrypted OSD is added.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    common = import ./common.nix {inherit top lib;};
    probe = {
      idr.ceph.clients.probe = {
        meshId = "e5e5e5e5e5e5";
        psk = common.key "client-psk";
        key = common.key "client-other";
        caps = {
          mon = "allow r";
          osd = "allow rw pool=data";
        };
      };
    };
    declaration = common.cluster probe;
    # A setting of every daemon changes; the administrator's key and a
    # manager's are rotated; an OSD is added.
    changed = common.cluster (lib.recursiveUpdate probe {
      idr.ceph = {
        settings.global.osd_op_complaint_time = 31;
        keys.admin = common.key "mirror-a";
        cluster.auth = {
          "mgr.a".key = common.key "mgr-c";
          "osd.3".key = common.key "osd-3";
        };
      };
    });
    changedDaemons = lib.recursiveUpdate common.daemons {
      beta.osd."3" = {
        device = "/dev/vdc";
        encryption.key = common.key "luks";
      };
    };
    # A service that writes to the cluster throughout.
    writer = name: declared: {
      imports = [top.self.modules.service.mesh declared.idr.ceph.clients.probe.module common.manual];
      idr.mesh.id = "e5e5e5e5e5e5";
      process.argv = [
        (guestPkgs.writeShellScript "probe-writes" ''
          export PATH=${lib.makeBinPath [guestPkgs.ceph guestPkgs.coreutils]}
          count=0
          while true; do
            count=$((count + 1))
            if timeout 20 rados --pool data put "probe-$((count % 8))" /etc/hostname 2>&1; then
              echo "$count" > "$RUNTIME_DIRECTORY/written"
            else
              date +%s >> "$RUNTIME_DIRECTORY/failures"
            fi
            sleep 0.5
          done
        '')
      ];
      systemd.service.serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = "probe";
        RuntimeDirectoryPreserve = true;
      };
    };
  in {
    checks.ceph-operations = pkgs.testers.runNixOSTest ({config, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-operations";

      nodes =
        lib.mapAttrs (name: local: {config, ...}: {
          imports = [(common.machine name)];
          system.services =
            {ceph = common.service declaration local;}
            // lib.optionalAttrs (name == "alpha") {probe = writer name config.system.services.ceph;};
          specialisation.changed.configuration.system.services = lib.mkForce ({
              ceph = common.service changed changedDaemons.${name};
            }
            // lib.optionalAttrs (name == "alpha") {probe = writer name config.specialisation.changed.configuration.system.services.ceph;});
        })
        common.daemons;

      testScript =
        common.script
        + ''
          import json

          machines = [alpha, beta, gamma]
          daemons = {"alpha": ["mon.a", "mgr.a", "mds.a", "osd.0"], "beta": ["mon.b", "mgr.b", "osd.1"], "gamma": ["mon.c", "osd.2"]}
          by_name = {"alpha": alpha, "beta": beta, "gamma": gamma}

          def generations():
              return {
                  daemon: by_name[machine].execute(f"cat /run/idr-ceph-ceph-{daemon}/generation")[1]
                  for machine, local in daemons.items()
                  for daemon in local
              }

          form_cluster((alpha, "probe"))
          alpha.wait_until_succeeds(healthy, timeout=240)
          started(alpha, "probe", 120)
          alpha.wait_until_succeeds("test -s /run/probe/written", timeout=120)
          # What it could not write while the cluster formed does not count.
          alpha.succeed("rm -f /run/probe/failures")
          before = generations()
          old_admin = alpha.succeed(admin + "auth get-key client.admin")
          old_manager = alpha.succeed(admin + "auth get-key mgr.a")

          with subtest("all machines take the change at once"):
              for machine in machines:
                  machine.succeed("systemd-run --unit=deploy /run/booted-system/specialisation/changed/bin/switch-to-configuration test")
              for machine in machines:
                  machine.wait_until_succeeds("systemctl show deploy.service --property=ActiveState --value | grep -E 'inactive|failed'", timeout=180)
                  machine.succeed("test \"$(systemctl show deploy.service --property=Result --value)\" = success")

          with subtest("every daemon restarts with the change, one at a time"):
              def restarted():
                  now = generations()
                  # A daemon that restarts has none for a moment.
                  return all(now[daemon] not in ["", before[daemon]] for daemon in before)
              retry(lambda _: restarted(), timeout_seconds=420)
              # No two daemons were down together: the client wrote throughout.
              alpha.fail("test -e /run/probe/failures")
              alpha.succeed("test \"$(cat /run/probe/written)\" -gt 20")
              alpha.wait_until_succeeds(healthy, timeout=240)

          with subtest("rotated keys are the cluster's, and their daemons run with them"):
              assert alpha.succeed(admin + "auth get-key client.admin") != old_admin
              assert alpha.succeed(admin + "auth get-key mgr.a") != old_manager
              alpha.wait_until_succeeds(admin + "mgr dump --format json | jq -e '([.active_name] + [.standbys[].name]) | sort == [\"a\", \"b\"]'", timeout=120)

          with subtest("an OSD is added on an encrypted volume"):
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 4'", timeout=240)
              beta.succeed("cryptsetup status idr-ceph-ceph-osd-3 | grep -q 'type: *LUKS2'")
              # The device holds nothing that tells what it is for.
              beta.fail("ceph-bluestore-tool show-label --dev /dev/vdc")
              print(json.dumps(generations()))
        '';
    });
  };
}
