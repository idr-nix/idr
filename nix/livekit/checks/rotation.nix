# The worker reads a single credential at startup. Its deployment can reach
# it before either server, or after both of them. One server alone accepting
# a new credential must never make the worker use it.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    lk = lib.getExe guest.livekit-cli;
    tone = import ./tone.nix guest;
    mediaId = "444444444444";
    workerId = "555555555555";
    # Public test credentials.
    initial = builtins.hashString "sha256" "initial";
    rotated = builtins.hashString "sha256" "rotated";
    value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
  in {
    checks.livekit-rotation = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      psk = value meshFixture.psk;
      server = secret: rotation: {config, ...}: let
        store = config.idr.valkey-client.media;
      in {
        imports = [
          top.self.modules.service.livekit
          nodes.alpha.system.services.store.idr.valkey.clients.media.module
        ];
        idr.mesh.id = mediaId;
        idr.mesh.rolling.admissionTimeoutSeconds = 6;
        idr.livekit = {
          replicas = {
            enable = true;
            count = 2;
            inherit psk;
          };
          settings.redis = {
            address = "${store.host}:${toString store.port}";
            username = store.user;
            password = store.password;
          };
          settings.prometheus.port = 6789;
          clients.worker = {
            meshId = workerId;
            inherit psk;
            apiSecret = value secret;
          };
          inherit rotation;
        };
      };
      worker = machine: {config, ...}: let
        inherit (config.idr.livekit-client.worker) credentials;
      in {
        imports = [machine.system.services.media.idr.livekit.clients.worker.module];
        idr.mesh.id = workerId;
        idr.secrets-restarts = [credentials.restartTarget];
        process.argv = ["${guest.coreutils}/bin/sleep" "infinity"];
        systemd.service.serviceConfig = {
          DynamicUser = true;
          LoadCredential = ["pair:${credentials.path}"];
        };
      };
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "livekit-rotation";
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta"] (_: {
          # Rolling back to A shortens retention so the worker can observe B expire.
          system.services.media = server initial {
            serverRetention = 75;
            clientRetention = 60;
          };
          specialisation.rotated.configuration.system.services.media = lib.mkForce (server rotated {});
        }))
        {
          alpha.system.services.store = {
            imports = [top.self.modules.service.valkey];
            idr.mesh.id = "666666666666";
            idr.dataDirs.default.path = "/srv/store";
            idr.valkey.clients.media = {
              meshId = mediaId;
              inherit psk;
              passwords = [(value "media-test-password")];
            };
          };
          gamma = {
            system.services.worker = worker nodes.alpha;
            specialisation.rotated.configuration.system.services.worker = lib.mkForce (worker nodes.alpha.specialisation.rotated.configuration);
          };
        }
      ];
      testScript =
        meshFixture.script
        + ''
          def ready(machine):
              machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/media/status.json", timeout=60)
              return machine.succeed("ip -n idr-mesh-media -j -6 addr show dev idr-mesh scope global | jq -er '.[0].addr_info[] | select(.prefixlen == 128) | .local'").strip()

          def deploy_server(machine, revision):
              show = "systemctl show media -P InvocationID"
              before = machine.succeed(show).strip()
              machine.succeed(f"/run/booted-system{revision}/bin/switch-to-configuration test", timeout=90)
              machine.wait_until_succeeds(f"test $({show}) != {before} && systemctl is-active media", timeout=60)
              ready(machine)

          def worker():
              return gamma.succeed("systemctl show worker -P InvocationID").strip()

          def credential(expected):
              filename = "/run/credentials/worker.service/pair"
              gamma.wait_until_succeeds(inside(f"jq -e '.api_secret == \"{expected}\"' {filename}", "worker"), timeout=60)
              return json.loads(gamma.succeed(inside(f"cat {filename}", "worker")))

          def cli(pair):
              return f"${lk} --api-key {pair['api_key']} --api-secret {pair['api_secret']}"

          def token(pair):
              # The same JWT must stay unexpired until we observe the server reject its key.
              return gamma.succeed(f"LK_NO_SKILLS_PROMPT=1 {cli(pair)} token create --create --list --valid-for 1h --token-only").strip()

          def twirp(jwt, address, method, body, status):
              return inside(
                  f"curl -gsS -o /dev/null -w '%{{http_code}}' -H 'Authorization: Bearer {jwt}' "
                  f"-H 'Content-Type: application/json' -d '{json.dumps(body)}' "
                  f"http://[{address}]:7880/twirp/livekit.RoomService/{method} | grep -qx {status}",
                  "worker",
              )

          def accepted(jwt):
              for address in servers:
                  gamma.wait_until_succeeds(twirp(jwt, address, "ListRooms", {}, 200), timeout=30)

          def publishing(pair):
              gamma.wait_until_succeeds(inside(
                  f"{cli(pair)} --url http://[{servers[0]}]:7880 room participants list lobby | grep -q 'caller (ACTIVE).*tracks: 1'",
                  "worker",
              ), timeout=30)

          def signal(name, address):
              gamma.succeed(f"systemd-run --unit={name} {network} ${lib.getExe guest.socat} TCP4-LISTEN:7900,bind=127.0.0.1,reuseaddr,fork TCP6:[{address}]:7880")
              gamma.wait_until_succeeds(inside("ss -lnt 'sport = :7900' | grep -q LISTEN", "worker"), timeout=10)

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          servers = [ready(alpha), ready(beta)]
          gamma.wait_for_unit("worker.service")
          old = credential("${initial}")
          a = token(old)
          accepted(a)
          before = worker()
          rotated = "/specialisation/rotated"
          network = "--property=NetworkNamespacePath=/run/idr-mesh-netns/worker/namespace"

          with subtest("the client receives B first and keeps signing with A through a partial deployment"):
              gamma.succeed(f"/run/booted-system{rotated}/bin/switch-to-configuration test")
              deploy_server(alpha, rotated)
              assert worker() == before
              assert credential("${initial}") == old
              accepted(a)

          with subtest("the worker joins with A on the updated replica while the other is still on A"):
              # Keep the room on alpha so that beta can drain with the call in progress.
              owner = alpha.succeed(inside(
                  """curl -gfsS 'http://[::1]:6789/metrics' | grep '^livekit_room_total{' | cut -d'"' -f2""",
                  "media",
              )).strip()
              assert owner.startswith("ND_")
              gamma.succeed(twirp(a, servers[0], "CreateRoom", {"name": "lobby", "node_id": owner}, 200))
              signal("first", servers[0])
              gamma.succeed(f"systemd-run --unit=caller {network} --setenv=HOME=/tmp {cli(old)} --url ws://127.0.0.1:7900 room join --identity caller --publish ${tone} lobby")
              publishing(old)

          with subtest("the last server accepting B activates the worker without a second client deployment"):
              deploy_server(beta, rotated)
              new = credential("${rotated}")
              assert old["api_key"] != new["api_key"] and worker() != before
              b = token(new)
              accepted(b)
              accepted(a)
              before = worker()

          with subtest("the participant using A reconnects through the other signal server"):
              gamma.succeed("systemctl stop first")
              signal("second", servers[1])
              gamma.wait_until_succeeds("journalctl -u caller --grep 'reconnected to room'", timeout=30)
              publishing(new)
              gamma.succeed("systemctl stop caller second")

          with subtest("both servers roll back first, while the worker still has B as its current secret"):
              deploy_server(alpha, "")
              # Beta can already accept A as its previous key during rollback.
              accepted(a)
              accepted(b)
              deploy_server(beta, "")
              assert credential("${initial}") == old and worker() != before
              accepted(a)

          with subtest("retirement retries a cancelled restart after the service turn is free"):
              # Occupy the turn beyond the admission timeout when B expires.
              # The definition is current, so the deployment has no retry pending.
              beta.wait_until_succeeds("idr-mesh turn acquire media hold", timeout=30)
              running = alpha.succeed("systemctl show media -P InvocationID")
              result = "/run/idr-mesh-roll/media/result.json"
              alpha.wait_until_succeeds(f"jq -e '.phase == \"failed\"' {result}", timeout=90)
              # The retry has to take a new turn, even if the cancelled job
              # stopped the unit that guards withdrawal.
              alpha.wait_until_succeeds(f"jq -e '.phase == \"waiting\"' {result}", timeout=30)
              assert alpha.succeed("systemctl show media -P InvocationID") == running
              alpha.succeed("jq -e 'length == 1' /run/idr-secrets/svc-media--livekit-keys")
              gamma.succeed(twirp(b, servers[0], "ListRooms", {}, 200))
              beta.succeed("idr-mesh turn release media hold")

          with subtest("the worker boots with A while the servers retire B"):
              gamma.reboot()
              gamma.wait_for_shutdown()
              gamma.start()
              gamma.wait_for_unit("worker.service")
              assert credential("${initial}") == old
              before = worker()
              for address in servers:
                  gamma.wait_until_succeeds(twirp(b, address, "ListRooms", {}, 401), timeout=160)
              alpha.wait_until_succeeds(f"jq -e '.phase == \"ready\"' {result}", timeout=30)
              assert alpha.succeed("systemctl show media -P InvocationID") != running
              assert worker() == before
              accepted(a)
        '';
    });
  };
}
