top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    serviceId = "777777777777";
    command = lib.getExe' pkgs.pkgsLinux.coreutils "test";
    declaration = pkgs.writeText "mesh-test-order";
  in {
    checks.mesh-rolling = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          leaseTTLSeconds = 12;
        })
      ];
      name = "mesh-rolling";
      nodes =
        lib.mapAttrs (name: node: let
          instance = body: {config, ...}: {
            imports = [
              (meshFixture.mkService {
                id = serviceId;
                peers = [serviceId];
                inherit body;
              })
            ];
            # A secret that the instance reads when it starts, and applies.
            idr.secrets.marker.template = "one";
            idr.mesh.declarations.order = {
              file = declaration "A";
              secrets = [config.idr.secrets.marker];
            };
            idr.secrets-restarts = [config.idr.secrets.marker.restartTarget];
            systemd.service.serviceConfig = {
              LoadCredential = ["marker:${config.idr.secrets.marker.path}"];
              # A runtime directory that no other user may enter, as Envoy's.
              RuntimeDirectory = "mesh-test-${body}";
              RuntimeDirectoryMode = "0700";
            };
            idr.mesh = {
              # beta's app resolves the instances.
              peers."333333333333".psk = meshFixture.secret "psk";
              rolling = {
                enable = true;
                minReady = lib.mkIf (body == "alpha-2") "33%";
                maxUnavailable = lib.mkIf (body == "beta") "67%";
                maxConcurrency = lib.mkIf (body == "alpha-2") (lib.mkDefault 1);
                drainSeconds =
                  if body == "beta"
                  then 3 # Stop the agent during routing grace.
                  else 2;
                restartCheck = [
                  (toString (pkgs.pkgsLinux.writers.writeNu "mesh-restart-check" ''
                    while ("/run/hold-${body}" | path exists) { sleep 100ms }
                    if ("/run/refuse-restart" | path exists) { exit 1 }
                  ''))
                ];
                # alpha's is waited out when its restart is refused; the others
                # wait for alpha's turn before their own.
                admissionTimeoutSeconds =
                  if body == "alpha"
                  then 22
                  else 60;
              };
              healthChecks.serving = {
                exec = [command "!" "-e" "/run/mesh-test-unready-${body}"];
                successThreshold = 1;
                failureThreshold = 1;
                intervalSeconds = 1;
              };
            };
          };
        in {
          imports = [node];
          environment.systemPackages = [(pkgs.pkgsLinux.callPackage ../declaration {})];
          # alpha runs a second instance of the same service.
          system.services =
            {rolling = instance name;}
            // lib.optionalAttrs (name == "alpha") {rolling-2 = instance "alpha-2";}
            // lib.optionalAttrs (name == "beta") {app.idr.mesh.peers.${serviceId}.psk = meshFixture.secret "psk";};
        }) {
          alpha.specialisation = let
            rollback = {
              system.services.rolling.idr.mesh.rolling.wait = 0;
              # A newer declaration than the other instances have.
              system.services.rolling.idr.mesh.declarations.order.file = lib.mkForce (declaration "B");
              systemd.services.rolling.environment.ROLLING_TEST_VERSION = "A";
              systemd.timers.idr-mesh-roll-retry.timerConfig = {
                OnActiveSec = lib.mkForce "3s";
                OnUnitInactiveSec = lib.mkForce "3s";
              };
            };
            firewall.systemd.services.idr-network-dns.environment.IDR_MESH_TEST_GENERATION = "firewall";
            firewall.system.services = lib.genAttrs ["rolling" "rolling-2"] (_: {
              idr.mesh.peers."333333333333".inbound.health = {
                proto = "tcp";
                port = 18080;
              };
              systemd.service.environment.ROLLING_TEST_VERSION = "firewall";
            });
          in {
            rollback.configuration = rollback;
            parallel.configuration.system.services.rolling.idr.mesh.rolling.maxUnavailable = 2;
            parallel.configuration.system.services.rolling-2.idr.mesh.rolling.maxConcurrency = null;
            verify.configuration.systemd.services.rolling-2.environment.ROLLING_TEST_VERSION = "verify";
            verify.configuration.idr.mesh.verificationTimeoutSeconds = 15;
            firewall.configuration = firewall;
            ordinary.configuration = {
              imports = [firewall];
              system.services = lib.genAttrs ["rolling" "rolling-2"] (_: {
                idr.mesh.rolling.enable = lib.mkForce false;
                idr.secrets.marker.template = lib.mkForce "three";
              });
            };
            # After it, only the secret changes: of the instance whose
            # rollouts a deployment does not wait for, and of the one whose
            # it does.
            rotated.configuration = {
              imports = [rollback];
              system.services = lib.recursiveUpdate (lib.genAttrs ["rolling" "rolling-2"] (_: {idr.secrets.marker.template = lib.mkForce "two";})) {
                # The older declaration again, deployed last.
                rolling.idr.mesh.declarations.order.file = lib.mkOverride 40 (declaration "A");
              };
            };
          };
          beta = {
            idr.network.physical.enable = true;
            idr.mesh.etcd.main.endpoint = lib.mkForce "https://etcd-alpha.example.test:2379";
            security.pki.certificateFiles = [../../etcd/checks/fixtures/ca.pem];
          };
        };
      testScript =
        meshFixture.script
        + ''
          import base64
          import hashlib

          setup_mesh()

          def declared(machine, unit="rolling"):
              settings = f"/etc/idr-mesh/declarations/{unit}.json"
              return f"idr-mesh-declaration check $(jq -r '.declarations[0] | .file, .current, .own' {settings})"

          def follows(machine, unit="rolling"):
              machine.wait_until_succeeds(declared(machine, unit), timeout=60)

          with subtest("a declaration is proposed although its workload started during an earlier look"):
              proposal = "idr-mesh-declare@rolling.service"
              alpha.wait_until_succeeds("ls /var/lib/idr-mesh/shared/rolling/*/values/.fresh.json", timeout=60)
              alpha.succeed(
                  f"mkdir -p /run/systemd/system/{proposal}.d",
                  "printf '[Service]\\nExecStartPost=/bin/sh -c \"while test -e /run/hold-proposal; do sleep 0.1; done\"\\n'"
                  f" > /run/systemd/system/{proposal}.d/hold.conf",
                  "systemctl daemon-reload",
                  "touch /run/hold-proposal",
                  f"systemctl --no-block restart {proposal}",
              )
              alpha.wait_until_succeeds(f"test $(systemctl show {proposal} -P SubState) = start-post")
              alpha.succeed("systemctl start rolling.service", "rm /run/hold-proposal")
              follows(alpha)
              # So is one whose stored value is lost during a look.
              stored = "test -e $(jq -r '.declarations[0].current' /etc/idr-mesh/declarations/rolling.json)"
              alpha.succeed("touch /run/hold-proposal", f"systemctl --no-block restart {proposal}")
              alpha.wait_until_succeeds(f"test $(systemctl show {proposal} -P SubState) = start-post")
              alpha.succeed(f"{admin} del {scope}${serviceId}/shared/order")
              alpha.wait_until_fails(stored, timeout=30)
              alpha.succeed("sleep 1", "rm /run/hold-proposal")
              follows(alpha)
              alpha.succeed(f"rm -r /run/systemd/system/{proposal}.d", "systemctl daemon-reload")

          for machine in members.values():
              machine.succeed("systemctl start rolling.service")
          alpha.succeed("systemctl start rolling-2.service")
          prefix = scope + "${serviceId}/"
          turn = f"{admin} get {prefix}turns/restart --prefix --print-value-only"
          def inv(machine, unit="rolling"):
              return machine.succeed(f"systemctl show --property=InvocationID --value {unit}.service").strip()

          def phase(machine, state, unit="rolling"):
              machine.wait_until_succeeds(f"jq -e '.phase == \"{state}\"' /run/idr-mesh-roll/{unit}/result.json", timeout=75)

          def held(machine, unit="rolling"):
              machine.wait_until_succeeds(f"jq -e '.phase == \"waiting\" and .reason == \"Another operation holds the service turn\"' /run/idr-mesh-roll/{unit}/result.json", timeout=75)

          def rearmed(machine, unit="rolling"):
              # A refusal leaves the companion failed until systemd starts it
              # again, which wait_for_unit takes for the end.
              machine.wait_until_succeeds(f"systemctl is-active idr-mesh-drain@{unit}.service", timeout=30)

          def all_ready():
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'length == 3 and all(.state == \"ready\")'", timeout=90)

          for machine in members.values():
              wait_registered(machine, "rolling")
              machine.wait_for_unit("idr-mesh-drain@rolling.service")
          wait_registered(alpha, "rolling-2")
          alpha.wait_for_unit("idr-mesh-drain@rolling-2.service")
          all_ready()

          def ignores(machine, unit="rolling"):
              machine.wait_until_succeeds(f"test \"$({declared(machine, unit)} > /dev/null; echo $?)\" = 1", timeout=60)

          def unknown(machine, unit="rolling"):
              machine.succeed(f"test \"$({declared(machine, unit)} > /dev/null; echo $?)\" = 2")

          with subtest("the instances follow one declaration"):
              follows(alpha)
              follows(alpha, "rolling-2")
              follows(beta)
          with subtest("the reports of instances whose runtime directories only they may enter list them in DNS"):
              alpha.succeed("test \"$(stat -c %a /run/mesh-test-alpha)\" = 700")
              beta.wait_until_succeeds(inside("getent ahostsv6 ${serviceId}.mesh") + " | awk '{print $1}' | sort -u | wc -l | grep -qx 3", timeout=60)
          with subtest("the peer file prefers registered replicas and keeps the others for an outage"):
              def peers(condition):
                  beta.wait_until_succeeds(inside(f"jq -e '{condition}' /run/idr-mesh/peers/${serviceId}.json"), timeout=60)

              peers(".instances | length == 3")
              alpha.succeed("systemctl freeze idr-mesh-agent.service")
              try:
                  peers("(.members | length == 3) and ([.members[] | select(.registered == false)] | length == 2) "
                        "and (.instances | length == 1 and .[0].registered != false)")
                  assert beta.succeed(request("${serviceId}")).strip() == "beta"
                  beta.succeed("touch /run/mesh-test-unready-beta")
                  peers(".instances | length == 2 and all(.registered == false)")
              finally:
                  alpha.succeed("systemctl thaw idr-mesh-agent.service")
                  beta.succeed("rm -f /run/mesh-test-unready-beta")
              all_ready()
              peers(".instances | length == 3 and all(.registered != false)")
          with subtest("the switch keeps the health requirement it saw before restarting"):
              def change(tag, generation):
                  old = inv(alpha, "rolling-2")
                  alpha.succeed(f"systemd-run --unit={tag} --property=Type=oneshot --remain-after-exit --no-block "
                                f"/run/booted-system{generation}/bin/switch-to-configuration test")
                  phase(alpha, "draining", "rolling-2")
                  alpha.succeed("touch /run/mesh-test-unready-alpha-2")
                  alpha.wait_until_succeeds(f"systemctl is-active rolling-2 && test $(systemctl show rolling-2 -P InvocationID) != {old}", timeout=45)
                  alpha.wait_until_succeeds("jq -e '.checks.serving == \"fail\"' /run/idr-mesh-readiness/rolling-2/status.json", timeout=20)

              change("healthy-switch", "/specialisation/verify")
              beta.succeed("touch /run/mesh-test-unready-beta")
              alpha.wait_until_succeeds(inside("jq -e 'any(.members[]; .state == \"unready\")' /run/idr-mesh/peers/${serviceId}.json", "rolling-2"), timeout=30)
              alpha.wait_until_succeeds("test $(systemctl show idr-mesh-verify -P ActiveState) = activating", timeout=30)
              alpha.succeed("test $(systemctl show healthy-switch -P ActiveState) = activating")
              alpha.wait_until_succeeds("systemctl is-failed healthy-switch.service", timeout=35)
              alpha.succeed("journalctl -u idr-mesh-verify.service --grep 'Mesh readiness timed out after 15s for rolling-2'",
                            "systemctl reset-failed healthy-switch.service",
                            "rm /run/mesh-test-unready-alpha-2")
              phase(alpha, "ready", "rolling-2")
              change("degraded-switch", "")
              alpha.wait_for_unit("degraded-switch.service", timeout=30)
              alpha.succeed("jq -e '.ready == false' /run/idr-mesh-readiness/rolling-2/status.json")
              alpha.succeed("rm /run/mesh-test-unready-alpha-2")
              beta.succeed("rm /run/mesh-test-unready-beta")
              all_ready()
              phase(alpha, "ready", "rolling-2")
          with subtest("plain restarts wait for their turn, also of two instances on one machine, with the old invocation still serving"):
              before = {name: inv(machine) for name, machine in members.items()}
              second = inv(alpha, "rolling-2")
              alpha.succeed("systemctl --no-block restart rolling.service")
              phase(alpha, "draining")
              # alpha keeps the turn while its replacement is unready.
              alpha.succeed("touch /run/mesh-test-unready-alpha")
              alpha.succeed("systemctl --no-block restart rolling-2.service")
              beta.succeed("systemctl --no-block restart rolling.service")
              # Refused by the holder, not only before asking.
              held(alpha, "rolling-2")
              held(beta)
              # Its replacement runs, unready, and the turn stays with it.
              old = before["alpha"]
              alpha.wait_until_succeeds(f"i=$(systemctl show --property=InvocationID --value rolling.service); [ -n \"$i\" ] && [ \"$i\" != {old} ] && jq -e --arg i \"$i\" '.invocation == $i and .checks.serving == \"fail\"' /run/idr-mesh-readiness/rolling/status.json", timeout=60)
              alpha.succeed("systemctl is-active rolling.service")
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix -w json | jq -e '[.kvs[].value | @base64d | fromjson | select(.state == \"ready\")] | length == 2'", timeout=30)
              alpha.succeed(f"{turn} | jq -e '.invocation == \"{old}\"'")
              assert inv(beta) == before["beta"] and inv(alpha, "rolling-2") == second
              beta.succeed("ip netns exec idr-mesh-rolling curl -gfsS --noproxy '*' http://[::1]:8080/")
              alpha.succeed("ip netns exec idr-mesh-rolling-2 curl -gfsS --noproxy '*' http://[::1]:8080/")
              # A waiting instance that ends, as one cut off by hand, has
              # nothing to withdraw: it restarts without the turn.
              beta.succeed("systemctl kill --kill-whom=main --signal=KILL rolling.service")
              phase(beta, "ready")
              alpha.succeed(f"{turn} | jq -e '.invocation == \"{old}\"'")
              alpha.succeed("rm /run/mesh-test-unready-alpha")
              phase(alpha, "ready")
              phase(alpha, "ready", "rolling-2")
              phase(beta, "ready")
              assert all(inv(machine) != before[name] for name, machine in members.items())
              assert inv(alpha, "rolling-2") != second
              # What a deployment that does not wait can poll for.
              alpha.wait_until_succeeds("idr-mesh status | jq -e '[.workloads[].rollout | select(.)] | length == 2 and all(.current)'", timeout=30)
              alpha.succeed("idr-mesh metrics /run/mesh-test.prom")
              labels = 'workload="rolling",service="${serviceId}"'
              alpha.succeed(f"grep -Fx 'idr_mesh_rollout_current{{{labels}}} 1' /run/mesh-test.prom")
              alpha.succeed(f"grep -Ex 'idr_mesh_rollout_info\\{{{labels},desired=\"([0-9a-f]{{64}})\",running=\"\\1\"\\}} 1' /run/mesh-test.prom")
              assert not alpha.succeed(turn).strip()
              # Both budgets allow two outages. The second instance still
              # waits for the only restart slot its policy permits.
              beta.succeed("touch /run/hold-beta", "systemctl --no-block restart rolling.service")
              phase(beta, "draining")
              second = inv(alpha, "rolling-2")
              alpha.succeed("systemctl --no-block restart rolling-2.service")
              held(alpha, "rolling-2")
              assert inv(alpha, "rolling-2") == second
              # One that ends while it drains gives its turn back.
              beta.succeed("systemctl kill --kill-whom=main --signal=KILL rolling.service", "rm /run/hold-beta")
              phase(beta, "ready")
              phase(alpha, "ready", "rolling-2")
              assert inv(alpha, "rolling-2") != second
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=30)

          with subtest("two reservations withdraw two healthy replicas and keep the third serving"):
              # All three policies now require one of the three to remain ready.
              alpha.succeed("/run/booted-system/specialisation/parallel/bin/switch-to-configuration test")
              all_ready()
              before = inv(alpha), inv(alpha, "rolling-2"), inv(beta)
              alpha.succeed("touch /run/hold-alpha /run/hold-alpha-2",
                            "systemctl --no-block restart rolling.service rolling-2.service")
              phase(alpha, "draining")
              phase(alpha, "draining", "rolling-2")
              alpha.succeed(f"{turn} | jq -es 'length == 2 and (map(.instance) | unique | length) == 2'")
              # The probes still pass for both old processes. Neither may
              # count towards the third restart or take traffic from a peer.
              alpha.succeed(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'length == 3 and all(.checks.serving == \"pass\") and ([.[] | select(.state == \"draining\")] | length) == 2'")
              beta.wait_until_succeeds(inside(
                  "jq -e '(.instances | length) == 1 and ([.members[] | select(.state == \"draining\")] | length) == 2' /run/idr-mesh/peers/${serviceId}.json"
              ), timeout=15)
              beta.wait_until_succeeds(inside("getent ahostsv6 ${serviceId}.mesh") + " | awk '{print $1}' | sort -u | wc -l | grep -qx 1", timeout=10)
              assert beta.succeed(request("${serviceId}")).strip() == "beta"
              beta.fail("idr-mesh turn acquire rolling maintenance")
              beta.succeed("systemctl --no-block restart rolling.service")
              held(beta)
              assert (inv(alpha), inv(alpha, "rolling-2"), inv(beta)) == before
              alpha.succeed("touch /run/mesh-test-unready-alpha", "rm /run/hold-alpha")
              alpha.wait_until_succeeds(f"test $(systemctl show rolling -P InvocationID) != {before[0]} && systemctl is-active rolling", timeout=15)
              held(beta)
              assert inv(beta) == before[2]
              alpha.succeed("rm /run/hold-alpha-2")
              phase(alpha, "ready", "rolling-2")
              # One slot frees up. The remaining unready replacement and
              # its reservation count only once.
              beta.wait_until_succeeds(f"test $(systemctl show rolling -P InvocationID) != {before[2]}", timeout=25)
              phase(beta, "ready")
              alpha.succeed(f"{turn} | jq -es 'length == 1 and .[0].invocation == \"{before[0]}\"'")
              assert inv(alpha, "rolling-2") != before[1]
              alpha.succeed("rm /run/mesh-test-unready-alpha")
              phase(alpha, "ready")
              assert not alpha.succeed(turn).strip()
              alpha.succeed("/run/booted-system/bin/switch-to-configuration test")
              all_ready()

          with subtest("a lost registration during routing grace requires a fresh withdrawal"):
              before = inv(beta)
              beta.succeed("systemctl --no-block restart rolling.service")
              phase(beta, "draining")
              beta.succeed("systemctl stop idr-mesh-agent.service")
              phase(beta, "waiting")
              assert inv(beta) == before
              beta.succeed("systemctl start idr-mesh-agent.service")
              phase(beta, "draining")
              phase(beta, "ready")
              assert inv(beta) != before
              all_ready()

          with subtest("a registration lost after routing grace requires a fresh withdrawal too"):
              before = inv(beta)
              beta.succeed("touch /run/hold-beta", "systemctl --no-block restart rolling.service")
              beta.wait_until_succeeds("pgrep -f [m]esh-restart-check")
              beta.succeed("systemctl restart idr-mesh-agent.service", "rm /run/hold-beta")
              phase(beta, "ready")
              assert inv(beta) != before
              all_ready()

          with subtest("a refused restart cancels the waiting systemd job and preserves its process"):
              beta.succeed("touch /run/mesh-test-unready-beta")
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'any(.state == \"unready\")'")
              before = inv(alpha)
              alpha.fail("systemctl restart rolling.service")
              assert inv(alpha) == before
              phase(alpha, "failed")
              rearmed(alpha)
              beta.succeed("rm /run/mesh-test-unready-beta")
              all_ready()
              alpha.succeed("systemctl restart rolling.service")
              phase(alpha, "ready")
              assert inv(alpha) != before

          with subtest("a failed application check cancels a restart after admission"):
              second = inv(alpha, "rolling-2")
              alpha.succeed("touch /run/refuse-restart")
              alpha.fail("systemctl restart rolling-2.service")
              assert inv(alpha, "rolling-2") == second
              phase(alpha, "failed", "rolling-2")
              rearmed(alpha, "rolling-2")
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=15)
              # A deployment ends with the refusal too, even when the machine
              # is too busy to report it at once.
              busy = "/run/systemd/system/idr-mesh-roll-failed@.service.d"
              alpha.succeed(
                  "printf '[Unit]\\nDefaultDependencies=no\\n[Service]\\nType=oneshot\\nExecStart=/run/current-system/sw/bin/sleep 4\\n' > /run/systemd/system/busy.service",
                  f"mkdir -p {busy} && printf '[Unit]\\nWants=busy.service\\nAfter=busy.service\\n' > {busy}/busy.conf",
                  "systemctl daemon-reload",
              )
              status, output = alpha.execute("/run/booted-system/specialisation/verify/bin/switch-to-configuration test 2>&1", timeout=60)
              assert status == 4 and "idr-mesh-roll-failed@rolling-2.service" in output, (status, output)
              assert inv(alpha, "rolling-2") == second
              alpha.succeed("rm /run/refuse-restart", f"rm -r {busy}", "systemctl daemon-reload", "systemctl reset-failed",
                            "/run/booted-system/bin/switch-to-configuration test")
              all_ready()

          with subtest("maintenance turns are operation specific"):
              beta.fail("ip route get 192.168.1.1")
              # The switch does not wait until the canceled restart gave its turn back.
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=15)
              alpha.succeed("idr-mesh turn acquire rolling work-a", "idr-mesh turn confirm rolling work-a")
              beta.fail("idr-mesh turn acquire rolling work-b")
              beta.succeed("idr-mesh turn release rolling work-b")
              alpha.succeed("idr-mesh turn confirm rolling work-a", "idr-mesh turn release rolling work-a")
              beta.succeed("idr-mesh turn acquire rolling work-b", "idr-mesh turn release rolling work-b")

          with subtest("a stopped replica keeps its registration and releases the turn"):
              beta.succeed("touch /run/refuse-restart", "systemctl stop rolling.service", "rm /run/refuse-restart")
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'length == 3 and any(.state == \"unready\")'")
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=40)
              # A third of three still leaves one ready during the restart.
              second = inv(alpha, "rolling-2")
              alpha.succeed("systemctl restart rolling-2.service")
              phase(alpha, "ready", "rolling-2")
              assert inv(alpha, "rolling-2") != second
              beta.succeed("systemctl start rolling")
              all_ready()
              alpha.succeed("systemctl stop rolling-2")
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'length == 3 and any(.state == \"unready\")'")
              # Two of three may be unavailable, including beta itself.
              before = inv(beta)
              beta.succeed("systemctl restart rolling")
              phase(beta, "ready")
              assert inv(beta) != before

          with subtest("removing a replica requires no operator retirement"):
              beta.succeed("systemctl stop idr-mesh-netns@rolling.service")
              alpha.succeed("systemctl stop idr-mesh-netns@rolling-2.service")
              alpha.wait_until_succeeds(f"{admin} get {prefix}instances/ --prefix -w json | jq -e '.count == 1'", timeout=40)
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=40)
              alpha.succeed("systemctl restart rolling.service")
              phase(alpha, "ready")
              alpha.succeed("jq -e .singleton /run/idr-mesh-roll/rolling/result.json")

          with subtest("a deferred rollback survives a refused restart and applies the requested generation"):
              rollback = "/run/booted-system/specialisation/rollback"
              before = inv(alpha)
              alpha.succeed("touch /run/hold-alpha", f"{rollback}/bin/switch-to-configuration test")
              # The switch brought the second registration back. Its unit is
              # started by hand, so the pending restart still needs a peer.
              alpha.succeed("systemctl start rolling-2.service")
              phase(alpha, "draining")
              alpha.succeed("touch /run/refuse-restart", "rm /run/hold-alpha")
              phase(alpha, "failed")
              assert inv(alpha) == before
              applied = "jq -e --rawfile running /run/credentials/rolling.service/idr-mesh-roll '.generation == $running' /etc/idr-mesh/rolling/rolling.json"
              alpha.fail(applied)
              alpha.succeed("idr-mesh status | jq -e '.workloads.rolling.rollout.current == false'")
              alpha.succeed("rm /run/refuse-restart")
              alpha.wait_until_succeeds(applied, timeout=60)
              alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.rolling.rollout.current'", timeout=30)
              assert inv(alpha) != before
              alpha.succeed("grep -zFxq ROLLING_TEST_VERSION=A /proc/$(systemctl show -p MainPID --value rolling.service)/environ")

              # This deployment brought a newer declaration.
              follows(alpha)
              # beta's instance stopped with its own, older declaration stored:
              # that value is no longer fresh, and tells nothing.
              settings = "/etc/idr-mesh/declarations/rolling.json"
              beta.succeed(f"test \"$(jq -r .value.declaration $(jq -r '.declarations[0].current' {settings}))\" = \"$(sha256sum $(jq -r '.declarations[0].file' {settings}) | cut -d ' ' -f 1)\"")
              unknown(beta)

          with subtest("a deployment that changes a secret restarts the instance that waits and stages the other's restart"):
              marker = "cat /run/credentials/{}.service/marker"
              alpha.succeed("systemctl start rolling-2.service")
              alpha.wait_until_succeeds(f"{admin} get {prefix}health/ --prefix --print-value-only | jq -es 'length == 2 and all(.state == \"ready\")'", timeout=60)
              # The second instance, with the older declaration, never takes it back.
              ignores(alpha, "rolling-2")
              alpha.succeed("systemctl start idr-mesh-declare@rolling-2.service")
              ignores(alpha, "rolling-2")
              follows(alpha)
              before = {unit: inv(alpha, unit) for unit in ("rolling", "rolling-2")}
              alpha.succeed("touch /run/hold-alpha", "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
              # The deployment waited for the turn and the restart of the one.
              assert inv(alpha, "rolling-2") != before["rolling-2"]
              assert alpha.succeed(marker.format("rolling-2")).strip() == "two"
              # A zero wait lets the switch finish while the restart check is held.
              phase(alpha, "draining")
              assert inv(alpha) == before["rolling"]
              alpha.succeed("idr-mesh status | jq -e '.workloads.rolling.rollout.current == false'")
              alpha.succeed("rm /run/hold-alpha")
              alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.rolling.rollout.current'", timeout=60)
              assert inv(alpha) != before["rolling"]
              assert alpha.succeed(marker.format("rolling")).strip() == "two"

          with subtest("a rollback to an older declaration is deployed last, and takes effect"):
              follows(alpha)
              follows(alpha, "rolling-2")

          with subtest("an instance with the older secret applies nothing"):
              beta.succeed("systemctl start rolling.service")
              ignores(beta)

          with subtest("a DNS and firewall change lets two local replicas restart by turns"):
              all_ready()
              resolver = inv(alpha, "idr-network-dns")
              before = {unit: inv(alpha, unit) for unit in ("rolling", "rolling-2")}
              alpha.succeed("/run/booted-system/specialisation/firewall/bin/switch-to-configuration test")
              all_ready()
              assert inv(alpha, "idr-network-dns") != resolver
              for unit, previous in before.items():
                  assert inv(alpha, unit) != previous
                  alpha.succeed(inside("nft list ruleset", unit) + " | grep 18080")

          with subtest("a new namespace waits for its own read of the declaration"):
              alpha.succeed("systemctl stop rolling-2.service", "systemctl stop idr-mesh-netns@rolling-2.service")
              # Leave the first instance's watch open with the same declaration
              # that the second instance has on disk. No new read can succeed.
              proxy = int(alpha.succeed("systemctl show -p MainPID --value idr-etcd-proxy-main.service"))
              assert proxy > 1
              alpha.succeed(f"kill -STOP {proxy}")
              try:
                  alpha.succeed("systemctl start rolling-2.service", declared(alpha))
                  for field in ("current", "own"):
                      alpha.succeed(f"cmp $(jq -r '.declarations[0].{field}' /etc/idr-mesh/declarations/rolling*.json)")
                  unknown(alpha, "rolling-2")
              finally:
                  alpha.succeed(f"kill -CONT {proxy}")
              follows(alpha, "rolling-2")
              all_ready()

          with subtest("turning off a machine's rolling restarts releases its turn and allows ordinary restarts"):
              assert alpha.succeed(marker.format("rolling-2")).strip() == "one"
              alpha.succeed("touch /run/mesh-test-unready-alpha-2", "systemctl restart rolling-2.service")
              other = inv(alpha)
              old = inv(alpha, "rolling-2")
              alpha.succeed(f"{turn} | grep .")
              alpha.succeed("/run/booted-system/specialisation/ordinary/bin/switch-to-configuration test")
              changed = inv(alpha, "rolling-2")
              assert changed != old and inv(alpha) != other
              alpha.wait_until_succeeds(f"test -z \"$({turn})\"", timeout=15)
              alpha.succeed("rm /run/mesh-test-unready-alpha-2")
              assert alpha.succeed(marker.format("rolling-2")).strip() == "three"
              alpha.succeed("systemctl restart rolling-2.service")
              assert inv(alpha, "rolling-2") != changed
              all_ready()

          with subtest("a restart can rely on more replicas than etcd's own transaction limit allows"):
              own = beta.succeed("ip netns exec idr-mesh-rolling wg show idr-mesh public-key").strip()
              records = {
                  base64.b64decode(entry["key"]).decode(): base64.b64decode(entry.get("value", "")).decode()
                  for entry in json.loads(alpha.succeed(f"{admin} get {prefix} --prefix -w json"))["kvs"]
              }
              instance = next(key for key, value in records.items() if "/instances/" in key and own in value).rsplit("/", 1)[1]
              lease = registration_lease(beta)
              for start in range(0, 200, 50):
                  puts = []
                  for number in range(start, start + 50):
                      copy = base64.b64encode(hashlib.sha256(str(number).encode()).digest()).decode()
                      for kind in ("instances", "health"):
                          value = json.dumps(records[f"{prefix}{kind}/{instance}"].replace(own, copy))
                          puts.append(f"put {prefix}{kind}/{0xff000000 + number:x} {value} --lease={lease}")
                  alpha.succeed(f"{admin} txn <<'EOF'\n\n" + "\n".join(puts) + "\n\n\nEOF")
              # beta's policy needs 67 of the 203 replicas.
              old = inv(beta)
              beta.succeed("systemctl restart rolling.service")
              assert inv(beta) != old
        '';
    });
  };
}
