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
    # A service that writes to the cluster throughout.
    writer = declared: {
      imports = [top.self.modules.service.mesh declared.idr.ceph.clients.probe.module common.manual];
      idr.mesh.id = "e5e5e5e5e5e5";
      process.argv = [
        (guestPkgs.writeShellScript "probe-writes" ''
          export PATH=${lib.makeBinPath [guestPkgs.ceph guestPkgs.coreutils]}
          count=0
          while true; do
            count=$((count + 1))
            if timeout 20 rados --pool data put "probe-$((count % 8))" /etc/hostname 2>&1; then
              echo "$count" > "$RUNTIME_DIRECTORY/written.next"
              mv "$RUNTIME_DIRECTORY/written.next" "$RUNTIME_DIRECTORY/written"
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
    # Each deployment changes daemons on all three machines. Splitting the
    # nine serial restarts leaves time for each cluster to boot and recover.
    check = {
      name,
      restart,
      changes,
      daemons ? common.daemons,
      script,
    }: let
      changed = common.cluster (lib.recursiveUpdate probe {
        idr.ceph = changes // {settings = lib.genAttrs restart (_: {debug_ms = "1/5";});};
      });
    in
      pkgs.testers.runNixOSTest {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        inherit name;

        nodes =
          lib.mapAttrs (name: local: {config, ...}: {
            imports = [(common.machine name)];
            system.services =
              {ceph = common.service declaration local;}
              // lib.optionalAttrs (name == "alpha") {probe = writer config.system.services.ceph;};
            specialisation.changed.configuration.system.services = lib.mkForce ({
                ceph = common.service changed daemons.${name};
              }
              // lib.optionalAttrs (name == "alpha") {probe = writer config.specialisation.changed.configuration.system.services.ceph;});
          })
          common.daemons;

        testScript =
          common.script
          + ''
            machines = [alpha, beta, gamma]
            daemons = {"alpha": ["mon.a", "mgr.a", "mds.a", "osd.0"], "beta": ["mon.b", "mgr.b", "osd.1"], "gamma": ["mon.c", "osd.2"]}
            by_name = {"alpha": alpha, "beta": beta, "gamma": gamma}

            def generations():
                return {
                    daemon: by_name[machine].execute(f"cat /run/idr-ceph-ceph-{daemon}/generation 2>/dev/null")[1].strip()
                    for machine, local in daemons.items()
                    for daemon in local
                }

            form_cluster((alpha, "probe"))
            alpha.wait_until_succeeds(healthy, timeout=240)
            # A new manager can still be opening authenticated connections
            # when the monitors first report HEALTH_OK.
            managers = admin + """mgr dump --format json | jq -e '.available and (([.active_name] + [.standbys[].name]) | sort == ["a", "b"])'"""
            alpha.wait_until_succeeds(managers, timeout=120)
            started(alpha, "probe", 120)
            alpha.wait_until_succeeds("test -s /run/probe/written", timeout=120)
            # What it could not write while the cluster formed does not count.
            alpha.succeed("rm -f /run/probe/failures")
            writes = int(alpha.succeed("cat /run/probe/written"))
            before: dict[str, str] = {}

            def baseline(_):
                before.update(generations())
                return all(before.values())

            retry(baseline, timeout_seconds=120)

            def wait_for_roll():
                affected = set(${builtins.toJSON restart})

                def restarted(_):
                    now = generations()
                    return all(now[d] and now[d] != before[d] for d in affected)

                retry(restarted, timeout_seconds=240)
                for machine in machines:
                    machine.wait_until_succeeds("test -z \"$(ls -A /var/lib/idr-ceph-roll-ceph)\"", timeout=90)
                now = generations()
                for daemon in before.keys() - affected:
                    assert now[daemon] == before[daemon], daemon
                alpha.wait_until_succeeds(healthy, timeout=240)
          ''
          + script
          + ''
            last = int(alpha.succeed("cat /run/probe/written"))
            alpha.wait_until_succeeds(f"test \"$(cat /run/probe/written)\" -gt {max(writes, last, 20)}", timeout=30)
            alpha.fail("test -e /run/probe/failures")
          '';
      };
  in {
    checks.ceph-operations = check {
      name = "ceph-operations";
      restart = ["mon.a" "mon.c" "mgr.a" "osd.1" "mds.a"];
      changes = {
        keys.admin = common.key "mirror-a";
        cluster.auth."mgr.a".key = common.key "mgr-c";
      };
      script = ''
        old_admin = alpha.succeed(admin + "auth get-key client.admin")
        old_manager = alpha.succeed(admin + "auth get-key mgr.a")

        with subtest("a held mesh turn lets deployment finish while changed Ceph daemons serve"):
            turn = "/etc/idr-mesh/bin/idr-mesh turn"
            gamma.wait_until_succeeds(f"{turn} acquire ceph test-ceph-maintenance", timeout=60)
            switch("changed", [alpha, beta])
            message = "grep -F 'Waiting for the mesh turn to restart'"
            alpha.wait_until_succeeds(f"journalctl -u ceph-roll --no-pager | {message}", timeout=90)
            pending = "cat /var/lib/idr-ceph-roll-ceph/*.json"
            attempt = alpha.succeed(pending)
            alpha.succeed("systemctl restart ceph-roll")
            invocation = alpha.succeed("systemctl show ceph-roll -p InvocationID --value").strip()
            alpha.wait_until_succeeds(f"journalctl _SYSTEMD_INVOCATION_ID={invocation} --no-pager | {message}", timeout=90)
            resumed = alpha.succeed(pending)
            assert resumed == attempt, f"{attempt} became {resumed}"
            held = generations()
            assert held == before, f"{before} became {held}"
            gamma.succeed(f"{turn} release ceph test-ceph-maintenance")
            switch("changed", [gamma])

        wait_for_roll()

        with subtest("rotated keys are the cluster's, and their daemons run with them"):
            assert alpha.succeed(admin + "auth get-key client.admin") != old_admin
            assert alpha.succeed(admin + "auth get-key mgr.a") != old_manager
            alpha.wait_until_succeeds(managers, timeout=120)
      '';
    };

    checks.ceph-osd-addition = check {
      name = "ceph-osd-addition";
      restart = ["mon.b" "mgr.b" "osd.0" "osd.2"];
      changes.cluster.auth."osd.3".key = common.key "osd-3";
      changes.cluster.auth."client.bootstrap-osd".key = common.key "mgr-c";
      daemons = lib.recursiveUpdate common.daemons {
        gamma.autoOsd.extra.device = "/dev/vdc";
        beta.osd."3" = {
          device = "/dev/vdc";
          encryption.key = common.key "luks";
        };
      };
      script = ''
        switch("changed")
        wait_for_roll()

        with subtest("a new automatic OSD leaves the declared number to the encrypted OSD"):
            alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 5'", timeout=240)
            gamma.succeed("grep -qx 4 /var/lib/private/idr-ceph-ceph/osd/auto-extra/whoami")
            beta.succeed("cryptsetup status idr-ceph-ceph-osd-3 | grep -q 'type: *LUKS2'")
            # The device holds nothing that tells what it is for.
            beta.fail("ceph-bluestore-tool show-label --dev /dev/vdc")
      '';
    };
  };
}
