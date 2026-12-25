# A running cluster changes its members. One that lost its drive is
# replaced. Then three more instances join as the second pool: the members
# take the pool up without a restart, also when the member that began it
# fails midway, and spread the objects to it. A member whose place was
# emptied stops, and the places of a machine that failed can be retired.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rustfs-members = pkgs.testers.runNixOSTest ({rustfsFixture, ...}: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "rustfs-members";
      defaults.system.services = lib.genAttrs ["first" "second"] (_: {idr.rustfs.cluster.rebalance = true;});

      testScript = ''
        ${rustfsFixture.script}
        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        for machine in members:
            machine.succeed("systemctl start --no-block first.service")
        for machine in members:
            machine.wait_for_unit("first.service", timeout=180)
        await_key("shop-1")
        gamma.succeed("systemctl start shop.service")
        write("object-0.txt", "0")
        gamma.succeed("for i in $(seq 1 29); do head -c 200000 /dev/urandom | base64 | " + shop("pipe s3://reports/object-$i.txt") + " || exit 1; done")

        with subtest("a member that lost its drive waits until its place is retired, takes it and gets the objects again"):
            lost = json.loads(gamma.succeed("cat /srv/first/instance-name.json"))["state"]
            place = next(label for label, name in pools(alpha)["aliases"].items() if name == lost)
            objects = int(gamma.succeed("ls /srv/first/data/reports | wc -l"))
            # As a new machine with a new disk under the same configuration.
            gamma.succeed(
                "systemctl stop first.service idr-mesh-netns@first.service",
                "find /srv/first/data -mindepth 1 -delete",
                "rm /srv/first/instance-name.json /var/lib/idr-mesh-agent/first/instance-id",
                "systemctl start --no-block first.service",
            )
            retry(lambda _: len(pools(alpha)["pending"]) == 1, timeout_seconds=90)
            gamma.fail("systemctl is-active first.service")
            assert pools(alpha)["aliases"][place] == lost
            alpha.wait_until_succeeds(f"idr-rustfs-cli first pools | grep -F '{lost}  absent'", timeout=30)
            alpha.succeed(f"idr-rustfs-cli first retire {place}")
            gamma.wait_for_unit("first.service", timeout=120)
            taken = pools(alpha)
            assert taken["pending"] == [] and taken["aliases"][place] not in (None, lost), taken
            gamma.wait_until_succeeds(f"test $(ls /srv/first/data/reports | wc -l) -eq {objects}", timeout=120)
            # Two of three drives serve the objects, one of them the new one.
            beta.succeed("systemctl stop first.service")
            gamma.wait_until_succeeds(shop("cat s3://reports/object-0.txt") + " | grep -Fx 0", timeout=30)
            gamma.wait_until_succeeds(shop("cat s3://reports/object-1.txt") + " > /dev/null", timeout=30)
            # No further member restarts meanwhile.
            alpha.fail("idr-rustfs-cli first restart-check 3")
            beta.succeed("systemctl start first.service")
            alpha.succeed("idr-rustfs-cli first restart-check 60")

        with subtest("a second pool joins while the first serves, although the member that began fails"):
            running = pids()
            gamma.succeed(
                "(while ! test -e /tmp/reads.stop; do "
                + "timeout 15 "
                + shop("cat s3://reports/object-0.txt")
                + " || echo failed >> /tmp/reads.failed; sleep 0.5; done; touch /tmp/reads.done) >/dev/null 2>&1 &"
            )
            # RustFS of the member that holds the lease is killed as it has
            # the members take the pool up, and systemd starts it again:
            # whichever member holds the lease then goes on from what the
            # cluster tells.
            failed = holder()
            failed.succeed(
                "(timeout 200 sh -c \"until journalctl --unit first-control.service --output cat | grep -qF 'The cluster takes up pool 2'; do sleep 0.1; done\""
                + " && sleep 1 && systemctl kill --signal=KILL first.service && touch /tmp/killed) >/dev/null 2>&1 &"
            )
            for machine in members:
                machine.succeed("systemctl start --no-block second.service")
            retry(lambda _: len(pools(alpha)["pools"]) == 2, timeout_seconds=90)
            failed.wait_until_succeeds("test -e /tmp/killed", timeout=120)
            retry(lambda _: [pool["state"] for pool in pools(alpha)["pools"]] == ["active", "active"], timeout_seconds=240)
            for machine in members:
                machine.wait_for_unit("second.service", timeout=60)
            gamma.succeed("touch /tmp/reads.stop")
            gamma.wait_until_succeeds("test -e /tmp/reads.done", timeout=30)
            gamma.fail("test -e /tmp/reads.failed")
            assert {name: pid for name, pid in pids().items() if name != failed.name} == {name: pid for name, pid in running.items() if name != failed.name}
            listed = json.loads(rc(alpha, "admin pool list rustfs --json"))["pools"]
            assert [pool["availability"] for pool in listed] == ["online", "online"], listed
            assert len(json.loads(gamma.succeed(shop("--json ls s3://reports/") + " | jq -s ."))) == 30
            gamma.succeed("echo after | " + shop("pipe s3://reports/after.txt"))

        with subtest("the objects spread to the new pool, and the cluster records it"):
            assert pools(alpha).get("rebalance", {"pool": 2})["pool"] == 2
            retry(lambda _: "rebalance" not in pools(alpha), timeout_seconds=60)
            moved = sum(int(machine.succeed("ls /srv/second/data/reports 2>/dev/null | wc -l")) for machine in members)
            assert moved > 3, moved
            gamma.succeed("for i in $(seq 0 29); do " + shop("cat s3://reports/object-$i.txt") + " > /dev/null || exit 1; done")
            assert all(counted(machine, "idr_rustfs_rebalance_failed") == 0 for machine in members)

        with subtest("retirement needs a registered observer with a current peer list"):
            name = json.loads(beta.succeed("cat /srv/second/instance-name.json"))["state"]
            place = next(label for label, held in pools(alpha)["aliases"].items() if held == name)
            for machine in [alpha, beta]:
                assert "still serves" in machine.fail(f"idr-rustfs-cli second retire {place} 2>&1")
            snapshot = "/run/idr-mesh-agent/peers/second.json"
            alpha.succeed(
                f"jq '.state.self.registrationPresent = false | .state.peers = []' {snapshot} >/tmp/unregistered",
                "touch /tmp/unreadable",
            )
            # Only the operator loses its view. The agent can still submit
            # proposals to etcd.
            for source, target in [
                ("/tmp/unregistered", snapshot),
                ("/tmp/unreadable", snapshot),
                ("/tmp/unreadable", "/var/lib/idr-mesh/shared/second/*/values/.fresh.json"),
            ]:
                for command in ["pools", f"retire {place}"]:
                    result = alpha.fail(f"unshare --mount sh -c 'mount --bind {source} {target} && idr-rustfs-cli second {command}' 2>&1")
                    assert "no current view" in result, result
            assert pools(alpha)["aliases"][place] == name

        with subtest("a member retired while its control unit was down stops when it returns"):
            beta.succeed("systemctl stop second-control.service", "systemctl is-active second.service")
            # Its place is emptied past the command, as that of a member that
            # the machine with the command does not reach.
            home = beta.succeed("echo /var/lib/idr-mesh/shared/second/*").strip()
            stored = json.loads(beta.succeed(f"cat {home}/values/${rustfsFixture.id}/rustfs-pools.json"))
            emptied = stored["value"]
            for pool in emptied["pools"]:
                pool["members"] = [None if member and member["name"] == name else member for member in pool["members"]]
            del emptied["aliases"][place]
            proposal = json.dumps({"replaces": stored["revision"], "value": emptied})
            beta.succeed(
                f"printf %s '{proposal}' | install -m 0640 -g idr-mesh /dev/stdin /var/lib/idr-mesh/drafts/rustfs-pools.json",
                f"mv -T /var/lib/idr-mesh/drafts/rustfs-pools.json {home}/proposals/rustfs-pools.json",
            )
            retry(lambda _: place not in pools(beta, "second")["aliases"], timeout_seconds=30)
            beta.succeed("systemctl is-active second.service", "systemctl start second-control.service")
            beta.wait_until_succeeds("journalctl --unit second.service --output cat | grep -F 'No place for this RustFS member'", timeout=60)
            # It waits at its start from then on.
            beta.succeed("sleep 10; test \"$(systemctl show second.service --property=SubState --value)\" = start-pre")
            gamma.succeed(shop("cat s3://reports/object-0.txt") + " | grep -Fx 0")

        with subtest("the places of a machine that failed are retired from another"):
            held = {label for label, name in pools(alpha)["aliases"].items() if name in [json.loads(gamma.succeed(f"cat /srv/{disk}/instance-name.json"))["state"] for disk in ["first", "second"]]}
            assert len(held) == 2, held
            # Nothing withdraws its registrations: the mesh tells that they
            # ran out, with the state that the members reported last.
            gamma.crash()
            for label in sorted(held):
                alpha.wait_until_succeeds(f"idr-rustfs-cli first pools | grep -E '^  {label}  .*  absent$'", timeout=90)
                alpha.succeed(f"idr-rustfs-cli first retire {label}")
            assert not held & set(pools(alpha)["aliases"]), pools(alpha)
            assert "empty place" in alpha.fail("idr-rustfs-cli first restart-check 0 2>&1")
      '';
    });
  };
}
