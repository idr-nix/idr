# Machines with different declarations, as when a deployment missed one: the
# cluster follows the one deployed last. A machine with an older one takes
# nothing back, and an older one that is deployed again is followed again.
# The monitors take a new key of theirs once every one of their machines has
# it, and run with the one before until then.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    declaration = common.cluster {};
    newer = common.cluster {
      idr.ceph.cluster.auth."client.late" = {
        key = common.key "client-other";
        caps.mon = "allow r";
      };
    };
    # The monitors get another key.
    rekeyed = common.cluster {idr.ceph.keys.mon = common.key "mgr-c";};
    # Each half forms a cluster of its own: together they outgrow a check's
    # time.
    check = name: variants: script:
      pkgs.testers.runNixOSTest {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        inherit name;

        nodes =
          lib.mapAttrs (machine: local: {
            imports = [(common.machine machine)];
            system.services.ceph = common.service declaration local;
            specialisation = lib.mapAttrs (_: variant: {configuration.system.services.ceph = lib.mkForce (common.service variant local);}) variants;
          })
          common.daemons;

        testScript =
          common.script
          + ''
            machines = [alpha, beta, gamma]
            lease = "nsenter --target \"$(systemctl show ceph-apply.service --property=MainPID --value)\" --mount -- cat /run/idr-mesh/leases/apply.json | jq -e .held"

            def holders():
                return [machine for machine in machines if machine.execute(lease)[0] == 0]

            form_cluster()
            alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)
            alpha.wait_until_succeeds(healthy, timeout=240)

          ''
          + script;
      };
  in {
    checks.ceph-declarations = check "ceph-declarations" {inherit newer;} ''
      with subtest("a machine with an older declaration takes nothing back"):
          retry(lambda _: len(holders()) == 1, timeout_seconds=60)
          first = holders()[0]
          others = [machine for machine in machines if machine is not first]
          # The newer declaration reaches the machine that applies.
          first.succeed("/run/booted-system/specialisation/newer/bin/switch-to-configuration test >&2", timeout=180)
          first.wait_until_succeeds(admin + "auth get client.late", timeout=120)
          # That machine is off: one with the older declaration applies.
          first.succeed("systemctl stop idr-mesh-netns@ceph.service")
          retry(lambda _: len([m for m in others if m.execute(lease)[0] == 0]) == 1, timeout_seconds=120)
          second = [m for m in others if m.execute(lease)[0] == 0][0]
          second.wait_until_succeeds("journalctl --unit ceph-apply.service --no-pager | grep -F 'a later declaration'", timeout=120)
          second.succeed("sleep 15")
          second.succeed(admin + "auth get client.late")
          first.succeed("systemctl start ceph.service")
          alpha.wait_until_succeeds(admin + "quorum_status --format json | jq -e '.quorum_names | length == 3'", timeout=180)

      with subtest("an older declaration that is deployed again is the latest"):
          first.succeed("/run/booted-system/bin/switch-to-configuration test >&2", timeout=180)
          alpha.wait_until_succeeds(admin + "auth ls --format json | jq -e '[.auth_dump[].entity] | index(\"client.late\") == null'", timeout=180)
    '';

    checks.ceph-monitor-keys = check "ceph-monitor-keys" {inherit rekeyed;} ''
      with subtest("the monitors keep their key until every machine has the new one"):
          stores: dict[BaseMachine, str] = {alpha: "a", beta: "b", gamma: "c"}
          before = {machine: machine.succeed(f"cat /var/lib/private/idr-ceph-ceph/mon/{name}/keyring") for machine, name in stores.items()}
          running = {machine: machine.succeed(f"systemctl show ceph-mon-{name}.service --property=MainPID --value") for machine, name in stores.items()}

          def deploy(some):
              for machine in some:
                  machine.succeed("systemd-run --unit=rekey /run/booted-system/specialisation/rekeyed/bin/switch-to-configuration test")
              for machine in some:
                  machine.wait_until_succeeds("systemctl show rekey.service --property=ActiveState --value | grep -E 'inactive|failed'", timeout=180)
                  machine.succeed("test \"$(systemctl show rekey.service --property=Result --value)\" = success")

          # Include the node that can apply the partial deployment.
          retry(lambda _: len(holders()) == 1, timeout_seconds=60)
          holder = holders()[0]
          peer, remaining = [machine for machine in machines if machine is not holder]
          updated = [holder, peer]
          deploy(updated)
          holder.wait_until_succeeds(
              f"jq -e '.value.keys | (.{stores[holder]} == .{stores[peer]} and .{stores[holder]} != .{stores[remaining]})' "
              "/var/lib/idr-mesh/shared/ceph/*/values/*/monkey.json",
              timeout=60,
          )
          alpha.succeed("sleep 20")
          for machine, name in stores.items():
              assert machine.succeed(f"cat /var/lib/private/idr-ceph-ceph/mon/{name}/keyring") == before[machine]
              assert machine.succeed(f"systemctl show ceph-mon-{name}.service --property=MainPID --value") == running[machine]
          alpha.succeed(admin + "quorum_status --format json | jq -e '.quorum_names | length == 3'")
          # A machine with the new key applies the declaration with the one
          # that the monitors have.
          since = int(holder.succeed("date +%s"))
          for machine in updated:
              machine.succeed("systemctl restart ceph-apply.service")
          retry(lambda _: any(machine.execute(f"jq -e '.state.ok and .state.time > {since}' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in updated), timeout_seconds=120)

      with subtest("a new key of the monitors is theirs once every machine has it"):
          deploy([remaining])
          for machine, name in stores.items():
              machine.wait_until_succeeds(f"journalctl --no-pager | grep -F 'Gave mon.{name} the declared key of the monitors'", timeout=120)
              assert machine.succeed(f"cat /var/lib/private/idr-ceph-ceph/mon/{name}/keyring") != before[machine]
          alpha.wait_until_succeeds(admin + "quorum_status --format json | jq -e '.quorum_names | length == 3'", timeout=180)
          # The declaration is applied with the new key.
          since = int(alpha.succeed("date +%s"))
          retry(lambda _: any(machine.execute(f"jq -e '.state.ok and .state.time > {since}' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in machines), timeout_seconds=180)
          alpha.wait_until_succeeds(healthy, timeout=180)
    '';
  };
}
