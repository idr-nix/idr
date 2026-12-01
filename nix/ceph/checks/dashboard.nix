# The dashboard as declared: its users, with their passwords, roles and
# states, and its certificate. A change to the declaration changes the
# users, and a user that someone made by hand goes.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    common = import ./common.nix {inherit top lib self';};
    ssl = {
      cert = common.key "dashboard-cert";
      certKey = common.key "dashboard-cert-key";
    };
    declaration = common.cluster {
      idr.ceph.cluster.mgr.dashboard = {
        users.operator = {
          password_hash = common.key "dashboard-hash";
          roles = ["read-only"];
          name = "Operator";
        };
        inherit ssl;
      };
    };
    # Another password and role for the user, and a second user, who may
    # not sign in.
    changed = common.cluster {
      idr.ceph.cluster.mgr.dashboard = {
        users.operator = {
          password_hash = common.key "dashboard-hash-other";
          roles = ["administrator"];
        };
        users.auditor = {
          password_hash = common.key "dashboard-hash";
          enabled = false;
        };
        inherit ssl;
      };
    };
  in {
    checks.ceph-dashboard = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-dashboard";

      nodes =
        lib.mapAttrs (name: local: {
          imports = [(common.machine name)];
          system.services.ceph = common.service declaration local;
          specialisation.changed.configuration.system.services.ceph = lib.mkForce (common.service changed local);
        })
        common.daemons;

      testScript =
        common.script
        + ''
          machines = [alpha, beta, gamma]

          def settled():
              # The declaration is applied, and nothing is left to change.
              retry(lambda _: any(machine.execute("jq -e '.state.ok and .state.changed == 0' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in machines), timeout_seconds=180)

          def sign_in(user, password):
              # The dashboard of the manager that serves, with its certificate.
              return alpha.execute(
                  "url=$(" + admin + "mgr services --format json | jq -r .dashboard) && "
                  + "nsenter --net=/run/idr-mesh-netns/ceph/namespace curl --silent --show-error --fail --insecure --max-time 20 "
                  + "--header 'Accept: application/vnd.ceph.api.v1.0+json' --header 'Content-Type: application/json' "
                  + f"--data '{{\"username\": \"{user}\", \"password\": \"{password}\"}}' \"''${{url}}api/auth\" | jq -e '.token != null'"
              )[0] == 0

          form_cluster()

          with subtest("the dashboard has the declared user and certificate"):
              alpha.wait_until_succeeds(admin + "dashboard ac-user-show operator --format json | jq -e '.roles == [\"read-only\"] and .name == \"Operator\" and .enabled'", timeout=240)
              retry(lambda _: sign_in("operator", "test-password"), timeout_seconds=180)
              assert not sign_in("operator", "other-password")
              alpha.succeed("url=$(" + admin + "mgr services --format json | jq -r .dashboard) && test \"''${url#https://}\" != \"$url\"")
              alpha.succeed(admin + "config-key get mgr/dashboard/crt | grep -F 'BEGIN CERTIFICATE'")
              settled()
              # A user that someone made by hand.
              alpha.succeed("echo stray-password-1A > /tmp/stray && " + admin + "dashboard ac-user-create stray -i /tmp/stray administrator --force-password")

          with subtest("a change to the declaration changes the users"):
              switch("changed")
              # The dashboard's users are the declared ones, with their new
              # password, role and state.
              alpha.wait_until_succeeds(admin + "dashboard ac-user-show --format json | jq -e 'sort == [\"auditor\", \"operator\"]'", timeout=180)
              alpha.wait_until_succeeds(admin + "dashboard ac-user-show operator --format json | jq -e '.roles == [\"administrator\"]'", timeout=120)
              alpha.succeed(admin + "dashboard ac-user-show auditor --format json | jq -e '.enabled == false'")
              retry(lambda _: sign_in("operator", "other-password"), timeout_seconds=120)
              assert not sign_in("operator", "test-password")
              assert not sign_in("auditor", "test-password")
              settled()
        '';
    };
  };
}
