# One pool of three members on three machines: it forms once all three are
# there, returns after all of them lost power, keeps the declared access and
# replaces its keys.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rustfs-cluster = pkgs.testers.runNixOSTest ({rustfsFixture, ...}: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "rustfs-cluster";

      testScript = ''
        ${rustfsFixture.script}
        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")

        with subtest("the first pool waits for its third member"):
            for machine in [alpha, beta]:
                machine.succeed("systemctl start --no-block first.service")
            retry(lambda _: len(pools(alpha)["pending"]) == 2, timeout_seconds=90)
            alpha.fail("systemctl is-active first.service")
            gamma.succeed("systemctl start --no-block first.service")
            for machine in members:
                machine.wait_for_unit("first.service", timeout=180)
            formed = pools(alpha)
            assert formed["pending"] == [] and [pool["state"] for pool in formed["pools"]] == ["active"], formed
            assert len({member["machine"] for member in formed["pools"][0]["members"]}) == 3, formed
            assert sorted(formed["aliases"]) == ["p1n1", "p1n2", "p1n3"], formed

        with subtest("the members create the declared bucket, policy and key for the shop"):
            await_key("shop-1")
            gamma.succeed("systemctl start shop.service")
            write("one.txt", "first")
            assert gamma.succeed(shop("cat s3://reports/one.txt")) == "first\n"
            gamma.fail(shop("mb s3://other"))
            assert json.loads(rc(alpha, "bucket version info rustfs/reports --json"))["enabled"]
            leader = holder()
            assert counted(leader, "idr_rustfs_access_refused") == 0 and counted(leader, "idr_rustfs_write_quorum") == 1

        with subtest("the cluster returns with its objects after every machine lost power"):
            for machine in members:
                machine.succeed("sync")
                machine.crash()
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            for machine in members:
                machine.succeed("systemctl start --no-block first.service")
            for machine in members:
                machine.wait_for_unit("first.service", timeout=180)
            assert pools(alpha)["aliases"] == formed["aliases"]
            gamma.succeed("systemctl start shop.service")
            gamma.wait_until_succeeds(shop("cat s3://reports/one.txt") + " | grep -Fx first", timeout=60)

        with subtest("the shop moves to a second key while RustFS runs on"):
            running = pids()
            together(*[lambda machine=machine: deploy(machine, "added") for machine in members])
            await_key("shop-2")
            assert gamma.succeed("cat /run/shop/access-key").strip() == "shop-1"
            together(*[lambda machine=machine: deploy(machine, "keys") for machine in members])
            gamma.wait_until_succeeds("grep -Fx shop-2 /run/shop/access-key", timeout=15)
            write("two.txt", "second")
            # The first key serves until it leaves the configuration.
            old_key = (
                'nsenter --target "$(systemctl show shop.service --property=MainPID --value)" --mount --net -- '
                "curl --silent --show-error --max-time 10 --output /dev/null --write-out '%{http_code}' "
                "--aws-sigv4 aws:amz:us-east-1:s3 --user shop-1:public-test-shop-1 "
                "http://${rustfsFixture.id}.mesh:9000/reports/two.txt"
            )
            assert gamma.succeed(old_key) == "200"
            assert pids() == running

        with subtest("a new secret key of the root user restarts the members by turns, while the shop writes"):
            gamma.succeed(
                # No write waits out a time in which no member serves.
                "(i=0; while ! test -e /tmp/writes.stop; do i=$((i + 1)); echo $i | timeout 10 "
                + shop("pipe s3://reports/during-$i.txt")
                + " || echo failed $i >> /tmp/writes.failed; sleep 1; done; touch /tmp/writes.done) >/dev/null 2>&1 &"
            )
            together(*[lambda machine=machine: deploy(machine, "rotated") for machine in members])
            gamma.succeed("touch /tmp/writes.stop")
            gamma.wait_until_succeeds("test -e /tmp/writes.done", timeout=30)
            gamma.fail("cat /tmp/writes.failed >&2; test -e /tmp/writes.failed")
            restarted = pids()
            assert all(restarted[name] != running[name] for name in running), (running, restarted)
            assert "reports" in rc(alpha, "bucket list rustfs")
            # The first key left the configuration with this deployment.
            gamma.wait_until_succeeds(old_key + " | grep -Fx 403", timeout=60)
            assert gamma.succeed(shop("cat s3://reports/one.txt")) == "first\n"
      '';
    });
  };
}
