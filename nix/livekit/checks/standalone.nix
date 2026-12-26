# The worker on alpha has independent keys for two servers on beta. It
# publishes over the mesh. The listener outside the mesh can reach only
# signalling through the worker and uses coturn for media.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    lk = lib.getExe guest.livekit-cli;
    tone = import ./tone.nix guest;
    mediaId = "444444444444";
    workerId = "555555555555";
    turnId = "666666666666";
    secondId = "777777777777";
    # Public test secrets.
    value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
    signingKey = builtins.hashString "sha256" "webhooks";
    audienceKey = builtins.hashString "sha256" "audience";
    turnSecret = value "livekit-test-turn-credentials";
    events = guest.linkFarm "livekit-hooks" {
      "cgi-bin/events" = guest.writers.writeNu "events" ''
        let body = (open --raw /dev/stdin | decode utf-8)
        let event = ({body: $body, token: $env.HTTP_AUTHORIZATION} | to json --raw)
        $"($event)\n" | save --append /run/worker/events
        print "Content-Type: text/plain"
        print ""
      '';
    };
  in {
    checks.livekit = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      psk = value meshFixture.psk;
      server = id: name: {
        imports = [top.self.modules.service.livekit];
        idr.mesh.id = id;
        idr.livekit.clients.${name} = {
          inherit psk;
          meshId = workerId;
          apiSecret = value (builtins.hashString "sha256" name);
        };
      };
      worker = nodes.alpha.system.services.worker.idr.livekit-client;
      metrics = nodes.beta.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.media.metrics.livekit.address;
    in {
      name = "livekit";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      nodes.alpha = {
        networking.firewall.trustedInterfaces = ["eth1"];
        environment.systemPackages = [guest.tcpdump];
        idr.network.namespaces.root.links.worker.proxies.signal = {
          listen = "127.0.0.1:17880";
          target = "${mediaId}.mesh:7880";
        };
        system.services.worker = {config, ...}: {
          imports = [
            nodes.beta.system.services.media.idr.livekit.clients.studio.module
            nodes.beta.system.services.second.idr.livekit.clients.hall.module
          ];
          idr.mesh.id = workerId;
          idr.mesh.peers.${mediaId}.inbound.events = {
            proto = "tcp";
            port = 8000;
          };
          process.argv = [
            (guest.writers.writeNu "worker" ''
              ${lib.concatMapStringsSep "\n" (client: ''
                let pair = (open --raw ${client.credentials.path} | from json)
                if $pair.api_key != (open --raw ${client.apiKey.path} | str trim) or $pair.api_secret != (open --raw ${client.apiSecret.path} | str trim) {
                  error make {msg: "inconsistent LiveKit credentials"}
                }
              '') (lib.attrValues config.idr.livekit-client)}
              exec ${guest.busybox}/bin/httpd -f -p "[::]:8000" "-h" ${events}
            '')
          ];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "worker";
          };
        };
      };
      nodes.beta = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        idr.network.physical.enable = true;
        idr.network.dns.nameservers = [meshFixture.instances.alpha.address];
        environment.systemPackages = [guest.iproute2];
        virtualisation.memorySize = lib.mkForce 2048;
        system.services = {
          media = {config, ...}: {
            imports = [(server mediaId "studio")];
            idr.mesh.peers.${turnId} = {
              inherit psk;
              inbound.rtc = {
                proto = "udp";
                port = 7882;
              };
            };
            idr.secrets = {
              webhook = value signingKey;
              audience = value audienceKey;
              turn = turnSecret;
            };
            idr.livekit.settings = {
              keys = {
                hook = config.idr.secrets.webhook;
                audience = config.idr.secrets.audience;
              };
              webhook = {
                api_key = "hook";
                urls = ["http://${workerId}.mesh:8000/cgi-bin/events"];
              };
              rtc.turn_servers = [
                {
                  host = meshFixture.instances.beta.address;
                  port = 3478;
                  protocol = "udp";
                  secret = config.idr.secrets.turn;
                }
              ];
            };
          };
          second = {
            imports = [(server secondId "hall")];
            idr.livekit.settings.port = 7980;
          };
          turn = {config, ...}: {
            imports = [top.self.modules.service.coturn];
            idr.mesh.id = turnId;
            idr.mesh.peers.${mediaId}.psk = psk;
            idr.secrets.rest = turnSecret;
            idr.coturn = {
              relay = "mesh";
              relayTo = [mediaId];
              public.sources = top.idr-lib.allNetworks;
              settings = {
                realm = "turn.test";
                use-auth-secret = true;
                static-auth-secret = config.idr.secrets.rest;
                no-tcp-relay = true;
              };
            };
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        import base64
        import hashlib
        import hmac

        def command(url, credentials, arguments):
            return inside(
                f'${guest.coreutils}/bin/env HOME=/tmp ${lk} --url {url} '
                f'--api-key "$(jq -r .api_key {credentials})" --api-secret "$(jq -r .api_secret {credentials})" {arguments}',
                "worker",
            )

        def studio(arguments):
            return command("${worker.studio.url}", "${worker.studio.credentials.path}", arguments)

        setup_mesh()
        for machine, unit in [(beta, "turn"), (beta, "media"), (beta, "second"), (alpha, "worker")]:
            machine.wait_for_unit(f"{unit}.service")
            wait_registered(machine, unit)

        with subtest("two independent servers on one machine accept their own client credentials"):
            for name, server, credentials in [
                ("studio", "${mediaId}", "${worker.studio.credentials.path}"),
                ("hall", "${secondId}", "${worker.hall.credentials.path}"),
            ]:
                alpha.wait_until_succeeds(inside(
                    f"jq -se '.[0].api_key == .[1].value.keys.{name}' "
                    f"{credentials} /run/idr-mesh/shared/{server}/livekit-keys.json",
                    "worker",
                ), timeout=60)
            alpha.wait_until_succeeds(studio("room list"), timeout=60)
            alpha.wait_until_succeeds(command("${worker.hall.url}", "${worker.hall.credentials.path}", "room list"), timeout=60)
            alpha.fail(command("${worker.studio.url}", "${worker.hall.credentials.path}", "room list"))
            alpha.succeed(studio("room create lobby"))

        with subtest("the application receives a webhook signed over the exact request body"):
            alpha.wait_until_succeeds("test -s /run/worker/events", timeout=45)
            event = json.loads(alpha.succeed("head -n 1 /run/worker/events"))
            header, payload, signature = event["token"].split(".")
            expected = hmac.digest(b"${signingKey}", f"{header}.{payload}".encode(), "sha256")
            assert base64.urlsafe_b64decode(signature + "==") == expected
            claims = json.loads(base64.urlsafe_b64decode(payload + "=="))
            assert claims["iss"] == "hook" and base64.b64decode(claims["sha256"]) == hashlib.sha256(event["body"].encode()).digest()
            data = json.loads(event["body"])
            assert data["event"] == "room_started" and data["room"]["name"] == "lobby", data

        with subtest("a mesh publisher sends audio to a subscriber through the public TURN listener"):
            publish = command("${worker.studio.wsUrl}", "${worker.studio.credentials.path}", "room join --identity singer --publish ${tone} lobby")
            alpha.succeed(f"systemd-run --unit=singer {publish}")
            alpha.wait_until_succeeds(studio("room participants list lobby") + " | grep 'singer (ACTIVE).*tracks: 1'", timeout=45)
            alpha.wait_until_succeeds("curl -fsS http://127.0.0.1:17880/", timeout=30)
            alpha.succeed("systemd-run --unit=listener --setenv=HOME=/tmp ${lk} --url ws://127.0.0.1:17880 --api-key audience --api-secret ${audienceKey} room join --identity listener --auto-subscribe lobby")
            alpha.wait_until_succeeds("journalctl -u listener --grep 'track subscribed.*audio.*singer'", timeout=45)
            alpha.succeed("timeout 20 tcpdump -ni eth1 -c 80 'udp src port 3478 and greater 120'")
            beta.wait_until_succeeds("ip netns exec telemetry-collector curl -fsS http://${metrics}/metrics | awk '/^livekit_packet_total\\{.*direction=\"outgoing\"/ {count += $2} END {exit count < 50}'", timeout=45)
            alpha.succeed("systemctl stop listener singer")

        with subtest("reassigning the server's mesh address changes its media candidate"):
            address = "jq -er .rtc.node_ip /run/idr-livekit-media/livekit.json"
            old = beta.succeed(address).strip()
            worker = alpha.succeed("systemctl show worker -P InvocationID")
            sibling = beta.succeed("systemctl show second -P InvocationID")
            beta.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/media/instance-id",
                         "systemctl start idr-mesh-agent")
            wait_registered(beta, "media")
            beta.wait_until_succeeds(f"{address} | grep -vxF {old}", timeout=60)
            new = beta.succeed(address).strip()
            alpha.wait_until_succeeds(inside(f"getent ahostsv6 ${mediaId}.mesh | grep -F {new}", "worker"), timeout=60)
            alpha.succeed(f"systemd-run --unit=another {publish}")
            alpha.wait_until_succeeds(studio("room participants list lobby") + " | grep 'singer (ACTIVE).*tracks: 1'", timeout=45)
            alpha.succeed("systemctl stop another")
            assert alpha.succeed("systemctl show worker -P InvocationID") == worker
            assert beta.succeed("systemctl show second -P InvocationID") == sibling
      '';
    });
  };
}
