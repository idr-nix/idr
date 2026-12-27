top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    pyroscopeId = "aaaaaaaaaaaa";
    s3Id = "b2b2b2b2b2b2";
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    profilecli = lib.getExe' top.self.packages.${system}.pyroscope-mesh "profilecli";
    ip = lib.getExe' pkgs.pkgsLinux.iproute2 "ip";
    nc = lib.getExe' pkgs.pkgsLinux.netcat-openbsd "nc";
  in {
    checks.pyroscope-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = meshFixture.secret "psk";
      replica = {config, ...}: {
        imports = [top.self.modules.service.pyroscope];
        idr.secrets.s3.exec = "printf %s public-test-secret";
        idr.mesh = {
          id = pyroscopeId;
          peers = {
            ${s3Id} = {inherit psk;};
            ${meshFixture.instances.alpha.id} = {
              inherit psk;
              inbound.http = {
                proto = "tcp";
                port = 4040;
              };
            };
          };
        };
        idr.pyroscope = {
          replicas = {
            enable = true;
            inherit psk;
          };
          settings.storage = {
            backend = "s3";
            s3 = {
              endpoint = "${s3Id}.mesh:7070";
              insecure = true;
              bucket_lookup_type = "path-style";
              bucket_name = "profiles";
              access_key_id = "public-test-access";
              secret_access_key = config.idr.secrets.s3;
            };
          };
        };
      };
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "pyroscope-replicas";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
        # A registered replica that does not run holds up the others' restarts.
        systemd.services."idr-mesh-netns@extra" = lib.mkIf (name == "beta") {wantedBy = lib.mkForce [];};
        system.services =
          {
            pyroscope = replica;
          }
          // lib.optionalAttrs (name == "beta") {
            extra = {
              imports = [replica];
              # Sorts before the generated names of the voters.
              idr.mesh.instanceName = "0";
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
          }
          // lib.optionalAttrs (name == "alpha") {
            app.idr.mesh.peers.${pyroscopeId} = {inherit psk;};
            s3 = lib.modules.importApply ../../testing/s3.nix {
              inherit top psk;
              meshId = s3Id;
              buckets = ["profiles"];
              clients = [pyroscopeId];
            };
          };
        specialisation.changed.configuration.system.services.pyroscope.idr.pyroscope.settings.limits.retention_period = "14d";
      });

      testScript =
        meshFixture.script
        + ''
          from shlex import quote
          from time import monotonic

          profile = "/run/pyroscope-test-profile.pb.gz"
          service_url = "http://${pyroscopeId}.mesh:4040"
          dns = inside("getent ahostsv6 ${pyroscopeId}.mesh") + " | awk '{print $1}' | sort -u"
          deploy = "pyroscope-test-deploy.service"
          curl = "curl --noproxy '*' --fail --silent --show-error --max-time 10"
          admin_url = "http://127.0.0.1:4042"

          def addresses_serving():
              return set(alpha.succeed(dns).split())

          def wait_serving(count):
              alpha.wait_until_succeeds(
                  dns + f" | wc -l | grep -Fx {count}",
                  timeout=60,
              )

          def metrics(machine, expression):
              metrics_url = inside(f"{curl} {admin_url}/metrics", "pyroscope")
              return metrics_url + " | grep -Fx " + quote(expression)

          def find_leader():
              leader = 'pyroscope_metastore_raft_state{state="Leader"} 1'
              leaders = [
                  name for name, machine in members.items()
                  if machine.execute(metrics(machine, leader))[0] == 0
              ]
              assert len(leaders) == 1, leaders
              return leaders[0]

          def mesh_address(machine, unit="pyroscope"):
              return machine.succeed(
                  inside(
                      "${ip} -json -6 address show dev idr-mesh scope global",
                      unit,
                  ) + " | jq -er '.[0].addr_info[] | select(.prefixlen == 128) | .local'"
              ).strip()

          def watch_health(machine, address):
              request = "/run/pyroscope-health-request"
              response = "/run/pyroscope-health-response"
              machine.succeed(f"printf '\\000\\000\\000\\000\\000' > {request}")
              watch = (
                  "curl --http2-prior-knowledge --no-buffer --silent --max-time 90 "
                  f"-H 'Content-Type: application/grpc' --data-binary @{request} "
                  f"http://[{address}]:9095/grpc.health.v1.Health/Watch"
              )
              # Pyroscope's mount namespace, which curl enters, is read-only
              # outside its own directories, so systemd writes the response.
              machine.succeed(
                  "systemd-run --quiet --unit=pyroscope-test-watch --setenv=PATH "
                  f"--property=StandardOutput=file:{response} -- " + inside(watch, "pyroscope")
              )
              machine.wait_until_succeeds(f"test -s {response}", timeout=10)

          def push(url, label):
              alpha.succeed(inside(
                  f"${profilecli} upload --url {quote(url)} --tenant-id test "
                  f"--override-timestamp --extra-labels service_name={label} {profile}"
              ), timeout=12)

          def query(url, label):
              selector = 'memory:inuse_space:bytes:space:bytes{service_name="' + label + '"}'
              command = (
                  f"{curl} -H 'X-Scope-OrgID: test' --get "
                  f"--data-urlencode {quote('query=' + selector)} "
                  f"--data-urlencode from=now-10m --data-urlencode until=now "
                  f"{quote(url + '/pyroscope/render')}"
              )
              alpha.wait_until_succeeds(inside(command) + " | jq -e '.flamebearer.numTicks > 0'", timeout=12)

          def invocation(machine):
              return machine.succeed("systemctl show -P InvocationID pyroscope.service").strip()

          # Pyroscope runs, and the mesh sends it no traffic.
          waiting = (
              "test $(systemctl show pyroscope -P SubState) = running && "
              "jq -e '.ready == false' /run/idr-mesh-readiness/pyroscope/status.json"
          )

          with subtest("The first replica is active while it waits for voters"):
              alpha.start()
              alpha.wait_for_unit("multi-user.target", timeout=120)
              alpha.wait_until_succeeds(waiting, timeout=60)
              first = invocation(alpha)
              alpha.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              alpha.succeed(waiting)
              assert invocation(alpha) == first

          setup_mesh()
          wait_serving(3)
          for machine in members.values():
              machine.wait_until_succeeds(
                  metrics(machine, "pyroscope_memberlist_client_cluster_members_count 3"),
                  timeout=20,
              )
          addresses = {name: mesh_address(machine) for name, machine in members.items()}
          endpoints = {name: f"http://[{address}]:4040" for name, address in addresses.items()}
          assert addresses_serving() == set(addresses.values())
          alpha.succeed(inside(f"{curl} {admin_url}/debug/pprof/heap", "pyroscope") + f" > {profile}")

          with subtest("A profile written to one replica is returned by the other two"):
              push(endpoints["alpha"], "before-stop")
              query(endpoints["beta"], "before-stop")
              query(endpoints["gamma"], "before-stop")

          with subtest("The client reaches the API and replica ports stay private"):
              for port in (7946, 9095, 9099):
                  alpha.fail(inside(f"${nc} -6 -z -w 2 {addresses['beta']} {port}"))
              alpha.fail(inside(f"${nc} -6 -z -w 2 {addresses['beta']} 4040", "pyroscope"))

          with subtest("A leader stops with an open health watch and the survivors keep serving"):
              leader_name = find_leader()
              elected = members[leader_name]
              writer, reader = (name for name in members if name != leader_name)
              watch_health(members[reader], addresses[leader_name])
              elected.succeed("systemctl stop pyroscope.service", timeout=60)
              wait_serving(2)
              assert addresses_serving() == {addresses[writer], addresses[reader]}
              query(endpoints[reader], "before-stop")
              push(endpoints[writer], "with-quorum")
              query(endpoints[reader], "with-quorum")

          with subtest("A fourth replica serves profiles without taking the absent leader's vote"):
              survivors = [members[writer], members[reader]]
              original = [invocation(machine) for machine in survivors]
              beta.succeed("systemctl start extra.service")
              wait_serving(3)
              fourth = mesh_address(beta, "extra")
              assert addresses_serving() == {addresses[writer], addresses[reader], fourth}
              members[reader].succeed(inside(f"${nc} -6 -z -w 2 {fourth} 9095", "pyroscope"))
              members[reader].fail(inside(f"${nc} -6 -z -w 2 {fourth} 9099", "pyroscope"))
              extra_url = f"http://[{fourth}]:4040"
              # After a rollback, an earlier release would refuse to start.
              beta.fail("test -e /var/lib/private/pyroscope-extra/idr-raft-members.json")
              query(extra_url, "before-stop")
              push(extra_url, "expanded")
              query(endpoints[reader], "expanded")

              # Keep the metastore and identity, lose only the address.
              elected.succeed("systemctl stop idr-mesh-netns@pyroscope.service")
              elected.wait_until_fails("test -e /run/idr-mesh-agent/registered/pyroscope", timeout=30)
              elected.succeed("rm /var/lib/idr-mesh-agent/pyroscope/instance-id")
              elected.succeed("systemctl start pyroscope.service")
              wait_serving(4)
              moved = mesh_address(elected)
              assert moved != addresses[leader_name]
              addresses[leader_name] = moved
              endpoints[leader_name] = f"http://[{moved}]:4040"
              alpha.wait_until_succeeds(metrics(alpha, "pyroscope_memberlist_client_cluster_members_count 4"), timeout=30)
              members[reader].succeed(inside(f"${nc} -6 -z -w 2 {moved} 9099", "pyroscope"))
              query(endpoints[leader_name], "with-quorum")
              beta.succeed("systemctl stop extra.service idr-mesh-netns@extra.service")
              beta.wait_until_fails("test -e /run/idr-mesh-agent/registered/extra", timeout=30)
              wait_serving(3)
              assert addresses_serving() == set(addresses.values())
              query(endpoints[leader_name], "expanded")
              assert [invocation(machine) for machine in survivors] == original

          with subtest("The same voters lead after the mesh lost their record"):
              key = f"{scope}${pyroscopeId}/shared/pyroscope-voters"
              record = admin + f"get --print-value-only {key}"
              voters = alpha.succeed(record).strip()
              alpha.succeed(admin + f"del {key}")
              alpha.wait_until_succeeds(f'test "$({record})" = {quote(voters)}', timeout=30)
              assert [invocation(machine) for machine in survivors] == original

              for machine in members.values():
                  machine.succeed("systemctl stop pyroscope.service", timeout=60)
              # A new replica comes first, before any that knows the voters. Its
              # offer is the third, but a registered replica has not started.
              offered = json.loads(voters)["names"][:2]
              alpha.succeed(admin + f"put {key} " + quote(json.dumps({"version": 1, "candidates": offered})))
              beta.succeed("rm -r /var/lib/private/pyroscope-extra", "systemctl start --no-block extra.service")
              alpha.wait_until_succeeds(f"{record} | jq -e '.candidates[2] == \"0\"'", timeout=60)
              for machine in members.values():
                  machine.succeed("systemctl start --no-block pyroscope.service")
              wait_serving(4)
              assert alpha.succeed(record).strip() == voters
              find_leader()
              extra_url = f"http://[{mesh_address(beta, 'extra')}]:4040"
              push(extra_url, "restored")
              for url in [*endpoints.values(), extra_url]:
                  query(url, "expanded")
                  query(url, "restored")
              beta.succeed("systemctl stop extra.service idr-mesh-netns@extra.service")
              beta.wait_until_fails("test -e /run/idr-mesh-agent/registered/extra", timeout=30)
              wait_serving(3)

          with subtest("A configuration deployment lets reads and writes continue"):
              original = {name: invocation(machine) for name, machine in members.items()}
              for machine in members.values():
                  machine.succeed(
                      "systemd-run --no-block --property=Type=oneshot --remain-after-exit "
                      f"--unit={deploy} /run/booted-system/specialisation/changed"
                      "/bin/switch-to-configuration test"
                  )
              deadline = monotonic() + 150
              samples = 0
              drained = set()
              while monotonic() < deadline:
                  states = [
                      machine.succeed(f"systemctl show -P ActiveState {deploy}").strip()
                      for machine in members.values()
                  ]
                  assert all(state in ("inactive", "activating", "active") for state in states), states
                  serving = addresses_serving()
                  assert len(serving) >= 2, serving
                  drained.update(set(addresses.values()) - serving)
                  if all(state == "active" for state in states):
                      break
                  label = f"rollout-{samples}"
                  push(service_url, label)
                  query(service_url, label)
                  query(service_url, "before-stop")
                  samples += 1
              else:
                  raise Exception("The Pyroscope deployments did not finish")
              assert drained == set(addresses.values()), drained
              wait_serving(3)
              for name, machine in members.items():
                  assert invocation(machine) != original[name]
                  machine.succeed("idr-mesh status | jq -e '.workloads.pyroscope.rollout.current'")
                  query(endpoints[name], "before-stop")

          with subtest("A voter cut off from its quorum stays active and recovers"):
              for machine in (beta, gamma):
                  machine.block()
              killed = invocation(alpha)
              alpha.succeed("systemctl kill --signal=KILL pyroscope.service")
              alpha.wait_until_succeeds(
                  f"test $(systemctl show pyroscope -P InvocationID) != {killed} && {waiting}",
                  timeout=60,
              )
              restarted = invocation(alpha)
              for machine in (beta, gamma):
                  machine.unblock()
              wait_serving(3)
              assert invocation(alpha) == restarted
              query(endpoints["alpha"], "before-stop")
        '';
    });
  };
}
