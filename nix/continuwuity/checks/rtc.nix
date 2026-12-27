top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    matrixId = "444444444444";
    mediaId = "555555555555";
    webhook = "http://${matrixId}.mesh:8008/_continuwuity/livekit/webhook";
    value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
    initial = builtins.hashString "sha256" "matrix-initial";
    rotated = builtins.hashString "sha256" "matrix-rotated";
    final = builtins.hashString "sha256" "matrix-final";

    # The CLI signs its own participant tokens. Join with the homeserver's
    # token using the LiveKit SDK already vendored for SIP.
    sip = top.self.packages.${guest.stdenv.hostPlatform.system}.livekit-sip;
    caller = sip.overrideAttrs {
      pname = "matrix-caller";
      inherit (sip) goModules;
      subPackages = ["cmd/caller"];
      postPatch = ''
        mkdir cmd/caller
        cat >cmd/caller/main.go <<'EOF'
        package main

        import (
            "fmt"
            "log"
            "os"
            "os/signal"
            "syscall"

            livekit "github.com/livekit/server-sdk-go/v2"
        )

        func main() {
            stop := make(chan os.Signal, 1)
            signal.Notify(stop, syscall.SIGTERM)
            left := make(chan livekit.DisconnectionReason, 1)
            room, err := livekit.ConnectToRoomWithToken(os.Args[1], os.Args[2], &livekit.RoomCallback{
                OnDisconnectedWithReason: func(reason livekit.DisconnectionReason) { left <- reason },
            })
            if err != nil {
                log.Fatal(err)
            }
            fmt.Println("joined", room.LocalParticipant.SID())
            select {
            case reason := <-left:
                fmt.Println("disconnected", reason)
            case <-stop:
                room.Disconnect()
            }
        }
        EOF
      '';
    };
  in {
    checks.continuwuity-rtc = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      media = secret: retention: {config, ...}: {
        imports = [top.self.modules.service.livekit];
        idr.mesh.id = mediaId;
        idr.secrets.events = {
          previousOf = config.idr.livekit.clients.matrix.apiSecret;
          retainFor = retention;
        };
        idr.livekit = {
          clients.matrix = {
            meshId = matrixId;
            psk = value meshFixture.psk;
            apiSecret = value secret;
          };
          rotation = {
            serverRetention = retention;
            clientRetention = retention - 10;
          };
          settings = {
            room.auto_create = false;
            token_revocation.enabled = true;
            keys.matrix-events = config.idr.secrets.events;
            webhook = {
              api_key = "matrix-events";
              urls = [webhook];
            };
            prometheus.port = 6789;
          };
        };
      };
      matrix = machine: {config, ...}: let
        registration = machine.system.services.media.idr.livekit.clients.matrix;
        client = config.idr.livekit-client.matrix;
      in {
        imports = [top.self.modules.service.continuwuity registration.module];
        idr.mesh.id = matrixId;
        idr.mesh.peers.${mediaId}.inbound.events = {
          proto = "tcp";
          port = 8008;
        };
        idr.secrets = {
          registration = value "registration-for-rtc";
          events = top.idr-lib.secretSourceOf registration.apiSecret;
          previous = {
            previousOf = config.idr.secrets.events;
            retainFor = machine.system.services.media.idr.livekit.rotation.serverRetention + 20;
          };
        };
        idr.continuwuity.settings.global = {
          server_name = "rtc.example.test";
          allow_registration = true;
          registration_token_file = config.idr.secrets.registration;
          matrix_rtc.livekit = {
            url = client.wsUrl;
            api_url = client.url;
            api_key = client.apiKey;
            api_secret_file = client.apiSecret;
            webhook_api_key = "matrix-events";
            webhook_secret_files = [config.idr.secrets.events config.idr.secrets.previous];
          };
        };
      };
      client = nodes.beta.system.services.matrix.idr.livekit-client.matrix;
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "continuwuity-rtc";
      nodes.alpha = {
        system.services.media = media initial 300;
        specialisation.rotated.configuration.system.services.media = lib.mkForce (media rotated 300);
        specialisation.final.configuration.system.services.media = lib.mkForce (media final 55);
      };
      nodes.beta = {
        virtualisation.memorySize = lib.mkForce 2048;
        system.services.matrix = matrix nodes.alpha;
        specialisation.rotated.configuration.system.services.matrix = lib.mkForce (matrix nodes.alpha.specialisation.rotated.configuration);
        specialisation.final.configuration.system.services.matrix = lib.mkForce (matrix nodes.alpha.specialisation.final.configuration);
      };
      testScript =
        meshFixture.script
        + builtins.readFile ./client.py
        + ''
          import base64
          import hashlib
          import hmac
          import time
          from datetime import timedelta

          server = Matrix(beta, "matrix")
          rtc = "/_matrix/client/v1/rtc"
          msc4140 = "/_matrix/client/unstable/org.matrix.msc4140"
          versions = inside("curl -gfsS http://[::1]:8008/_matrix/client/versions", "matrix")
          media_ready = inside("curl -fsS ${client.url}/", "matrix")

          def issue(token):
              return server.request("POST", rtc + "/livekit/get_token", call, token)["jwt"]

          def claims(jwt):
              return json.loads(base64.urlsafe_b64decode(jwt.split(".")[1] + "=="))

          def expect(machine, service, args, expected, timeout):
              command = shlex.join(["curl", "-sS", "--max-time", "5", "-o", "/dev/null", "-w", "%{http_code}", *args])
              probe = inside(command, service) + f" | grep -qx {expected}"
              retry(lambda _: machine.execute(probe)[0] == 0, timeout=timedelta(seconds=timeout))

          def validate(jwt, expected):
              expect(beta, "matrix", ["-H", f"Authorization: Bearer {jwt}", "${client.url}/rtc/validate"], expected, 75)

          def webhook(secret, expected, event, timeout=5):
              def encode(data):
                  return base64.urlsafe_b64encode(data).decode().rstrip("=")

              body = json.dumps(event)
              digest = base64.b64encode(hashlib.sha256(body.encode()).digest()).decode()
              payload = {"iss": "matrix-events", "exp": int(time.time()) + 300, "sha256": digest}
              signed = encode(b'{"alg":"HS256","typ":"JWT"}') + "." + encode(json.dumps(payload).encode())
              token = signed + "." + encode(hmac.digest(secret.encode(), signed.encode(), "sha256"))
              expect(alpha, "media", ["-H", f"Authorization: {token}", "--json", body, "${webhook}"], expected, timeout)

          def join(unit, jwt):
              status, output = beta.execute(
                  f"systemd-run --unit={unit} --description={unit} " + inside(f"${caller}/bin/caller {url} {jwt}", "matrix"),
              )
              assert status == 0, output
              beta.wait_until_succeeds(f"journalctl -u {unit} --grep 'joined PA_'", timeout=30)

          def schedule_leave():
              return server.request("PUT", room_path + f"/delayed_event/m.rtc.member/{uuid4()}", {
                  "delay_ms": 180000, "content": {"slot_id": call["slot_id"], "member": None},
              }, bob)["delay_id"]

          # The requests Matrix JS SDK makes in an encrypted room.
          def schedule_encrypted_leave():
              return server.request("PUT", msc4140 + f"/rooms/{room}/delayed_event/m.room.encrypted/{uuid4()}", {
                  "delay_ms": 180000, "content": encrypted_leave,
                  "org.matrix.msc4354.sticky_duration_ms": 3600000,
              }, bob)["delay_id"]

          def update_leave(delay_id, action):
              server.request("POST", msc4140 + f"/delayed_events/{delay_id}/{action}", token=bob)

          def delegate(delay_id):
              server.request("POST", rtc + "/livekit/delegate_delayed_leave", {**call, "delay_id": delay_id}, bob)

          def leave_status(delay_id):
              return server.request("GET", f"/_matrix/client/v1/delayed_events/{delay_id}", token=bob)

          def count(metric):
              return int(alpha.succeed(inside(
                  f"curl -gfsS http://[::1]:6789/metrics | awk '/^{metric}/ {{n += $2}} END {{print n+0}}'", "media",
              )))

          # The webhook sender may still lack a DNS record for a restarted
          # homeserver even after the homeserver can reach the SFU.
          def ready():
              beta.wait_until_succeeds(versions, timeout=60)
              beta.wait_until_succeeds(media_ready, timeout=60)
              alpha.wait_until_succeeds(inside("curl -fsS http://${matrixId}.mesh:8008/_matrix/client/versions", "media"), timeout=60)

          def deploy(machine, revision):
              unit = "media" if machine is alpha else "matrix"
              show = f"systemctl show {unit} -P InvocationID"
              before = machine.succeed(show).strip()
              machine.succeed(f"/run/booted-system/specialisation/{revision}/bin/switch-to-configuration test", timeout=90)
              machine.wait_until_succeeds(f"test $({show}) != {before} && systemctl is-active {unit}", timeout=60)
              ready()

          def selected(secret):
              # The selector can finish before the running homeserver has
              # picked up the new credentials.
              beta.wait_until_succeeds(inside(
                  f"jq -er 'select(.api_secret == \"{secret}\") | .api_key' ${client.credentials.path}", "matrix",
              ) + " | grep -Ff - /run/continuwuity-matrix/continuwuity.toml", timeout=60)
              ready()

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.wait_for_unit("media.service")
          beta.wait_for_unit("matrix.service")
          selected("${initial}")
          first = beta.succeed("cat /run/continuwuity-matrix/first-account-token").strip()
          alice = server.register("alice", "alice-test-password", first)
          bob = server.register("bob", "bob-test-password", "registration-for-rtc")
          bob_id = "@bob:rtc.example.test"
          room = server.request("POST", "/_matrix/client/v3/createRoom", {"invite": [bob_id]}, alice)["room_id"]
          room_path = f"/_matrix/client/v3/rooms/{room}"
          url = "${client.wsUrl}"
          call = {"url": url, "room_id": room, "slot_id": "m.call#room", "member_id": "phone"}
          encrypted_leave = {"algorithm": "m.megolm.v1.aes-sha2", "session_id": "session", "ciphertext": "leave"}

          with subtest("clients find the features that calls need"):
              features = server.request("GET", "/_matrix/client/versions")["unstable_features"]
              for msc in ("msc4140", "msc4140.stable", "msc4195.stable", "msc4354"):
                  assert features.get(f"org.matrix.{msc}") is True, features

          with subtest("an invitation alone cannot obtain a join token"):
              transports = server.request("GET", rtc + "/transports", token=alice)["transports"]
              assert {"type": "m.livekit", "url": url} in transports, transports
              server.request("POST", rtc + "/livekit/get_token", call, bob, status=403)
              server.request("POST", room_path + "/join", {}, bob)
              jwt = issue(bob)
              grants = claims(jwt)
              assert grants["video"]["roomJoin"] and not grants["video"]["roomCreate"]
              validate(jwt, 200)

          with subtest("a real disconnect sends the delegated leave"):
              join("caller", jwt)
              first_leave = schedule_leave()
              delegate(first_leave)
              beta.succeed("systemctl stop caller")
              retry(lambda _: "event_id" in leave_status(first_leave).get("finalised", {}), timeout=timedelta(seconds=20))

          with subtest("the new session replaces its delayed leave and survives a duplicate disconnect"):
              join("rejoined", jwt)
              retry(lambda _: count('livekit_webhook_dispatch_total.*status="success"') >= 4, timeout=timedelta(seconds=15))
              superseded = schedule_leave()
              delegate(superseded)
              current = schedule_encrypted_leave()
              scheduled = leave_status(current)["delayed_since_ts"]
              update_leave(current, "restart")
              assert leave_status(current)["delayed_since_ts"] > scheduled
              delegate(current)
              delegate(current)
              assert set(leave_status(superseded)["finalised"]) == {"finalised_ts"}
              late = {"event": "participant_left", "room": {"name": grants["video"]["room"]},
                      "participant": {"identity": grants["sub"]}}
              # The receiver acknowledges before checking SFU membership.
              # The 30s recovery sweep can account for at most one of these
              # two observations during the test.
              participants = 'livekit_node_twirp_request_status.*method="ListParticipants".*status="200"'
              for _ in range(2):
                  before = count(participants)
                  webhook("${initial}", 200, late)
                  retry(lambda _: count(participants) > before, timeout=timedelta(seconds=8))
              assert "finalised" not in leave_status(current)
              update_leave(current, "send")
              event_id = leave_status(current)["finalised"]["event_id"]
              sent = server.request("GET", room_path + f"/event/{event_id}", token=alice)
              assert (sent["type"], sent["content"]) == ("m.room.encrypted", encrypted_leave), sent

          with subtest("a kick removes the active participant and revokes the token"):
              # LiveKit rejects tokens issued strictly before the revocation second.
              beta.wait_until_succeeds(f"test $(date +%s) -gt {grants['nbf']}", timeout=5)
              server.request("POST", room_path + "/kick", {"user_id": bob_id}, alice)
              beta.wait_until_succeeds("journalctl -u rejoined --grep 'disconnected removed by server'", timeout=25)
              server.request("POST", rtc + "/livekit/get_token", call, bob, status=403)
              validate(jwt, 401)

          with subtest("the homeserver deploys first and signs with A until LiveKit accepts B"):
              a = issue(alice)
              deploy(beta, "rotated")
              assert claims(issue(alice))["iss"] == claims(a)["iss"]
              webhook("${initial}", 200, late)
              deploy(alpha, "rotated")
              selected("${rotated}")
              b = issue(alice)
              assert claims(b)["iss"] != claims(a)["iss"]
              validate(a, 200)
              validate(b, 200)

          with subtest("the SFU deploys C while the homeserver only knows A and B"):
              deploy(alpha, "final")
              # The homeserver asks the SFU for its rooms every 30s. If it did
              # while the SFU restarted, it holds the missing name for the
              # 5s TTL of the mesh's records.
              expect(beta, "matrix", ["--globoff", "--json", json.dumps(call), "-H", f"Authorization: Bearer {alice}", server.base_url + rtc + "/livekit/get_token"], 200, 15)
              assert claims(issue(alice))["iss"] == claims(b)["iss"]
              validate(b, 200)
              webhook("${final}", 401, late)
              retry(lambda _: count('livekit_webhook_dispatch_total.*status="success"') >= 1, timeout=timedelta(seconds=15))

          with subtest("both directions retire B after the homeserver switches to C"):
              deploy(beta, "final")
              selected("${final}")
              c = issue(alice)
              assert claims(c)["iss"] not in {claims(a)["iss"], claims(b)["iss"]}
              webhook("${rotated}", 200, late)
              validate(c, 200)
              validate(b, 401)
              webhook("${rotated}", 401, late, timeout=105)
              webhook("${final}", 200, late)
              validate(issue(alice), 200)
        '';
    });
  };
}
