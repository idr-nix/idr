top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.team-ssh-revocation = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ./fixtures/team-ssh-fixture.nix top)];
      name = "team-ssh-revocation";

      nodes.machine.specialisation.revoked.configuration.idr.test.revokedMembers = ["Temporary"];
      nodes.machine.specialisation.socket.configuration.services.openssh.startWhenNeeded = true;

      testScript = ''
        start_all()
        machine.wait_for_unit("sshd.service")
        machine.succeed("date -s '2027-09-07 17:00:00 UTC'")

        with subtest("authenticated connections release their startup slots"):
            machine.succeed("sshd -T | grep -ix 'PerSourceMaxStartups 10'")
            for i in range(11):
                machine.succeed(f"ssh -MNf -S /run/master-{i} permanent")
            for i in range(11):
                machine.succeed(f"ssh -S /run/master-{i} -O exit permanent")

        with subtest("authenticate both members before updating the team"):
            temporary_user, permanent_user = machine.succeed(
                "set -e; ssh temporary whoami; ssh permanent whoami"
            ).splitlines()
            assert temporary_user.strip() == "root"
            assert permanent_user.strip() == "root"

        with subtest("retain a socket-activated session while switching to routed SSH and revoking a member"):
            machine.succeed("/run/booted-system/specialisation/socket/bin/switch-to-configuration test")
            machine.wait_for_unit("sshd.socket")
            master = "ssh -S /run/old-session"
            machine.succeed(f"{master} -MNf -o 'ProxyCommand=ip netns exec physical ${lib.getExe pkgs.netcat} %h %p' permanent")
            machine.succeed(
                "/run/booted-system/specialisation/revoked/bin/switch-to-configuration test",
                timeout=180,
            )
            machine.wait_for_unit("sshd.service")
            machine.succeed(f"{master} -O check permanent", f"{master} -O exit permanent")

        with subtest("deny the removed member while retaining the other grant"):
            status, output = machine.execute("ssh temporary whoami 2>&1")
            assert status == 255 and "Permission denied" in output, output
            # The expiring grant is still well within its validity period: its
            # removal, not the server clock, must account for the denial.
            permanent_user = machine.succeed(
                "set -e; ssh permanent whoami; "
                "test $(date +%s) -lt $(date -d '2027-09-07 18:00:00 UTC' +%s)"
            ).strip()
            assert permanent_user == "root"
      '';
    };
  };
}
