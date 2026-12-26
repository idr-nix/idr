# Two telephones at a carrier hear one another through one LiveKit room.
# Each call uses a different bridge replica, even during a key change.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    lk = lib.getExe guest.livekit-cli;
    tone = import ../../livekit/checks/tone.nix guest;
    phone = import ../../sip/checks/baresip.nix {pkgs = guest;};
    handset = port: control: tone: let
      directory = phone {
        listen = "192.168.1.1:${toString port}";
        account = "<sip:${toString port}@192.168.1.1>;regint=0;answermode=auto;catchall=yes";
        inherit control tone;
      };
    in {
      serviceConfig = {
        ExecStart = "${lib.getExe guest.baresip} -f ${directory}";
        WorkingDirectory = "/tmp";
      };
    };
    mediaId = "444444444444";
    bridgeId = "555555555555";
    gatewayId = "666666666666";
    value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
    operator = builtins.hashString "sha256" "public-operator";
    first = builtins.hashString "sha256" "public-bridge-a";
    second = builtins.hashString "sha256" "public-bridge-b";
    redis = db: {
      address = "${db.host}:${toString db.port}";
      username = db.user;
      password = db.password;
    };
  in {
    checks.livekit-sip = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      psk = value meshFixture.psk;
      store = nodes.alpha.system.services.store.idr.valkey;
      media = nodes.alpha.system.services.media.idr.livekit;
      bridge = {config, ...}: let
        client = config.idr.livekit-client.telephony;
        sip = config.idr.sip;
      in {
        imports = [
          top.self.modules.service.livekit-sip
          top.self.modules.service.sip
          media.clients.telephony.module
          store.clients.bridge.module
        ];
        idr.mesh.id = bridgeId;
        idr.livekit-sip = {
          replicas = {
            enable = true;
            inherit psk;
          };
          settings = {
            api_key = client.apiKey;
            api_secret = client.apiSecret;
            ws_url = client.wsUrl;
            redis = redis config.idr.valkey-client.bridge;
            sip_port = sip.port;
            rtp_port = "${toString sip.mediaPorts.from}-${toString sip.mediaPorts.to}";
            prometheus_port = 6790;
          };
        };
        idr.sip = {
          health.port = config.idr.livekit-sip.settings.health_port;
          mediaPorts = {
            from = 10000;
            to = 10100;
          };
          authentication = {
            username = "gateway";
            password = value "gateway-test";
          };
          gateways.main = {
            id = gatewayId;
            inherit psk;
            trunks.carrier = {
              host = "192.168.1.1";
              port = 5090;
              domain = "carrier.test";
              sources = ["192.168.1.1/32"];
              numbers = ["+4930111"];
              recording = true;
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
      name = "livekit-sip";
      defaults.virtualisation.memorySize = lib.mkForce 1536;
      nodes = lib.mkMerge [
        (lib.genAttrs ["beta" "gamma"] (_: {
          system.services.bridge = bridge;
          specialisation.rotated.configuration.system.services.bridge.idr.secrets.livekit-telephony = lib.mkForce (value second);
        }))
        {
          alpha = {
            environment.systemPackages = [guest.netcat-openbsd guest.tcpdump];
            networking.firewall.trustedInterfaces = ["eth1"];
            systemd.services.caller = handset 5091 5601 400;
            systemd.services.callee = handset 5090 5600 1000;
            system.services.store = {
              imports = [top.self.modules.service.valkey];
              idr.mesh.id = "777777777777";
              idr.dataDirs.default.path = "/srv/store";
              idr.valkey.clients =
                lib.mapAttrs (name: meshId: {
                  inherit psk meshId;
                  passwords = [(value "public-${name}-password")];
                }) {
                  media = mediaId;
                  bridge = bridgeId;
                };
            };
            system.services.media = {config, ...}: {
              imports = [top.self.modules.service.livekit store.clients.media.module];
              idr.mesh.id = mediaId;
              idr.secrets.operator = value operator;
              idr.livekit = {
                settings = {
                  redis = redis config.idr.valkey-client.media;
                  keys.operator = config.idr.secrets.operator;
                };
                clients.telephony = {
                  meshId = bridgeId;
                  inherit psk;
                  apiSecret = lib.mkDefault (value first);
                };
                rotation = {
                  serverRetention = 100;
                  clientRetention = 70;
                };
              };
            };
            specialisation.rotated.configuration.system.services.media.idr.livekit.clients.telephony.apiSecret = value second;
          };
          beta = {
            environment.systemPackages = [guest.sox];
            idr.network.dns.nameservers = ["192.168.1.1"];
            system.services.gateway = {
              imports = [nodes.gamma.system.services.bridge.idr.sip.gateways.main.module];
              idr.mesh.id = gatewayId;
              idr.sip.gateway.recordings.fileName = "%{direction}/%H%M%S-%c-%t";
            };
          };
        }
      ];

      testScript = ''
        ${meshFixture.script}
        import re

        room = "nsenter --net=/run/idr-mesh-netns/media/namespace ${lk} --url http://127.0.0.1:7880"
        admin_lk = room + " --api-key operator --api-secret ${operator}"
        publisher = inside("${lk} --url ws://${mediaId}.mesh:7880 --api-key operator --api-secret ${operator}", "bridge")
        switch = "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
        namespace = "nsenter --net=/run/idr-mesh-netns/bridge/namespace "
        invocation = "systemctl show -P InvocationID bridge"
        calls = namespace + "curl -fsS http://127.0.0.1:6790/metrics | grep '^livekit_sip_calls_active{.* 1$'"

        def healthy(count):
            beta.wait_until_succeeds(
                f"""grep -qx 'idr_sip_instances_healthy{{gateway="gateway",application="${bridgeId}"}} {count}' /run/idr-sip-gateway/metrics.prom""",
                timeout=90,
            )

        def dial():
            answered = "journalctl -u caller | grep -c 'Call established'"
            previous = int(alpha.succeed(answered + " || true"))
            alpha.succeed("echo '/dial sip:+4930111@192.168.1.2' | nc -u -q 0 127.0.0.1 5601")
            alpha.wait_until_succeeds(f"test $({answered}) -gt {previous}", timeout=30)
            alpha.wait_until_succeeds(admin_lk + " room participants list lobby | grep 'sip_.*(ACTIVE)'", timeout=30)

        def call_out(destination, request=""):
            alpha.succeed(
                f"{admin_lk} sip participant create --trunk {trunk} --call +4930555 --room {destination} --identity outbound --wait {request}",
                timeout=40,
            )
            alpha.wait_until_succeeds(admin_lk + f" room participants list {destination} | grep 'outbound (ACTIVE)'", timeout=30)

        def restarted(machine, before):
            machine.wait_until_succeeds(
                f"test $({invocation}) != {before} && jq -e .ready /run/idr-mesh-readiness/bridge/status.json",
                timeout=60,
            )

        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        alpha.succeed("systemctl start caller.service callee.service")
        healthy(2)
        alpha.wait_until_succeeds(admin_lk + " room list", timeout=60)
        alpha.succeed(admin_lk + " sip inbound create --name carrier --auth-user gateway --auth-pass gateway-test")
        alpha.succeed(admin_lk + " sip dispatch create --name lobby --direct lobby")
        created = alpha.succeed(admin_lk + " sip outbound create --name carrier --address carrier.test --numbers +4930999")
        trunk = re.findall(r"ST_\w+", created)[0]

        with subtest("the server accepts the next credential and an old bridge dials the carrier"):
            published = inside("jq -er .value.keys.telephony /run/idr-mesh/shared/${mediaId}/livekit-keys.json", "bridge")
            beta.wait_until_succeeds(published, timeout=60)
            initial = beta.succeed(published).strip()
            old = f"{room} --api-key {initial} --api-secret ${first} room list"
            alpha.succeed(old, switch)
            beta.wait_until_succeeds(f"test $({published}) != {initial}", timeout=60)
            alpha.succeed(old)
            call_out("lobby")
            holder, other = (beta, gamma) if beta.execute(calls)[0] == 0 else (gamma, beta)
            holder.succeed(calls)
            other.fail(calls)

        with subtest("the outbound bridge drains and the other bridge takes an inbound call into the same room"):
            previous = holder.succeed(invocation).strip()
            holder.succeed("systemd-run --unit=rotate " + switch)
            holder.wait_until_succeeds("journalctl -u bridge --grep 'waiting for calls to finish'", timeout=60)
            healthy(1)
            dial()
            other.succeed(calls)
            holder.succeed(calls)
            alpha.sleep(6)
            alpha.succeed("echo '/hangup' | nc -u -w1 127.0.0.1 5601")
            alpha.succeed(admin_lk + " room participants remove --room lobby outbound")
            restarted(holder, previous)
            healthy(2)

        with subtest("each telephone heard the other one's tone through the two bridges"):
            for direction, tones in [("inbound", [400, 1000]), ("outbound", [1000, 400])]:
                path = "/var/lib/idr-sip/gateway/recordings/ready/" + direction
                beta.wait_until_succeeds(f"test -s {path}/*-mix.wav", timeout=45)
                for channel, tone in enumerate(tones, 1):
                    frequency = int(beta.succeed(f"sox {path}/*-mix.wav -n remix {channel} stat 2>&1 | awk '/Rough/ {{print $3}}'"))
                    assert abs(frequency - tone) < tone * 0.15, (direction, channel, frequency)

        with subtest("the second bridge updates and the old key expires"):
            previous = other.succeed(invocation).strip()
            other.succeed(switch)
            restarted(other, previous)
            healthy(2)
            alpha.wait_until_fails(old, timeout=130)
            # After expiry the server answers locally before the mesh puts it back in DNS.
            gamma.wait_until_succeeds(publisher + " room list", timeout=60)
            alpha.fail(old)

        with subtest("a bridge cut off from Valkey loses new calls to its peer"):
            # An inbound call keeps ringing until someone in the room publishes.
            gamma.succeed(f"systemd-run --unit=singer --setenv=HOME=/tmp {publisher} room join --identity singer --publish ${tone} lobby")
            alpha.wait_until_succeeds(admin_lk + " room participants list lobby | grep 'singer (ACTIVE).*tracks: 1'", timeout=30)
            beta.succeed(
                namespace + "nft add table inet outage",
                namespace + "nft 'add chain inet outage output { type filter hook output priority -50; }'",
                namespace + "nft 'add rule inet outage output tcp dport 6379 reject with tcp reset'",
            )
            healthy(1)
            dial()
            gamma.succeed(calls)
            beta.succeed(namespace + "nft delete table inet outage")
            healthy(2)

        with subtest("after the host of the incoming call fails, the surviving bridge can dial and send DTMF"):
            gamma.crash()
            healthy(1)
            # An RFC 4733 end packet for digit 6 on the carrier's RTP port.
            alpha.succeed(
                "systemd-run --unit=keypad tcpdump -n -i eth1 -c 1 "
                "'udp dst portrange 40000-40999 and src host 192.168.1.2 "
                "and udp[4:2] = 24 and udp[20] = 6 and udp[21] & 128 != 0'"
            )
            alpha.wait_until_succeeds("journalctl -u keypad --grep 'listening on eth1'", timeout=10)
            call_out("recovered", "${guest.writeText "digits.json" (builtins.toJSON {dtmf = "6";})}")
            beta.succeed(calls)
            alpha.wait_until_succeeds("journalctl -u keypad --grep '1 packet captured'", timeout=15)
            alpha.succeed(admin_lk + " room participants remove --room recovered outbound")
      '';
    });
  };
}
