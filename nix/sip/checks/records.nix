top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    voiceId = "666666666666";
    gatewayId = "777777777777";
    baresipDir = import ./baresip.nix {pkgs = pkgsLinux;};
    # The application, which answers calls and calls out with a tone of
    # 1000 Hz.
    app = baresipDir {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes";
      control = 5600;
      tone = 1000;
    };
    # The provider, a phone on the trunk's address, which answers and calls
    # with a tone of 400 Hz.
    provider = baresipDir {
      listen = "192.168.1.1:5090";
      account = "<sip:provider@192.168.1.1>;regint=0;answermode=auto;catchall=yes";
      control = 5601;
      tone = 400;
    };
    s3 = prefix: {
      endpoint = "http://192.168.1.1:9000";
      bucket = "records";
      inherit prefix;
      accessKeyId = "records";
      secretAccessKey.exec = "printf %s records-secret";
    };
  in {
    checks.sip-records = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "sip-records";

      defaults = {
        environment.systemPackages = [pkgsLinux.tcpdump pkgsLinux.netcat-openbsd pkgsLinux.jq pkgsLinux.sox pkgsLinux.curl];
        networking.firewall.filterForward = true;
        virtualisation.memorySize = lib.mkForce 1536;
      };

      nodes = {
        # The application, the provider and an S3 service.
        alpha = {
          environment.systemPackages = [pkgsLinux.awscli2];
          networking.firewall.trustedInterfaces = ["eth1"];
          system.services.voice = {
            imports = [top.self.modules.service.sip];
            idr.mesh.id = voiceId;
            # The stand-ins also send SIP from other ports than the application's,
            # where the gateway's later answers reach them.
            idr.mesh.firewall.input = "udp dport 5062-5099 accept";
            # The stand-ins' media ports: those of sipp, LiveKit and baresip.
            idr.sip.mediaPorts = {
              from = 6000;
              to = 40999;
            };
            idr.sip.gateways.main = {
              id = gatewayId;
              psk.exec = "printf %s ${meshFixture.psk}";
              trunks.carrier = {
                host = "192.168.1.1";
                port = 5090;
                domain = "carrier.test";
                sources = ["192.168.1.1/32"];
                numbers = ["+4930111" "+4930112" "+4930113"];
                recording = true;
              };
            };
            process.argv = [(lib.getExe pkgsLinux.baresip) "-f" app];
            systemd.service = {
              imports = [(import ./mesh-address.nix {pkgs = pkgsLinux;})];
              wantedBy = lib.mkOverride 900 [];
              serviceConfig = {
                DynamicUser = true;
                WorkingDirectory = "/tmp";
                Restart = "always";
                RestartSec = 2;
              };
            };
          };
          systemd.services.provider.serviceConfig = {
            ExecStart = "${lib.getExe pkgsLinux.baresip} -f ${provider}";
            WorkingDirectory = "/tmp";
          };
          # An S3 service on a directory: nixpkgs marks its MinIO insecure.
          systemd.services.s3.serviceConfig = {
            ExecStart = "${lib.getExe pkgsLinux.versitygw} --access records --secret records-secret --port :9000 posix /var/lib/s3";
            StateDirectory = "s3";
          };
        };
        # The gateway, with records that go to S3 every ten seconds: CDRs and
        # captures by the short form, recordings through rclone's own options.
        beta = {
          nodes,
          config,
          ...
        }: {
          # The gateway resolves no names of the internet.
          idr.network.dns.nameservers = ["192.168.1.1"];
          system.services.gateway = {
            imports = [
              top.self.modules.service.sip-gateway
              nodes.alpha.system.services.voice.idr.sip.gateways.main.module
            ];
            idr.mesh.id = gatewayId;
            idr.secrets.sip-upload.exec = "printf %s records-secret";
            idr.sip.gateway = {
              cdrs = {
                enable = true;
                rotation = 10;
                s3 = s3 "cdrs/";
              };
              captures = {
                enable = true;
                media = true;
                rotation = 10;
                s3 = s3 "captures/";
              };
              recordings = {
                fileName = "%{direction}/%{called}-%H%M%S-%c-%t";
                upload = {
                  path = "records/recordings";
                  remote = {
                    type = "s3";
                    provider = "Other";
                    endpoint = "http://192.168.1.1:9000";
                    access_key_id = "records";
                    secret_access_key = config.system.services.gateway.idr.secrets.sip-upload;
                    no_check_bucket = true;
                  };
                };
              };
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
            # Run the checks with each uploader's UID, groups and mounts.
            systemd.services = lib.mapAttrs' (kind: denied:
              lib.nameValuePair "upload-${kind}" {
                serviceConfig.ExecStartPre =
                  map (dir: "${pkgsLinux.coreutils}/bin/test ! -x ${dir}")
                  (["/run/idr-sip-gateway" "/var/lib/idr-sip-gateway"] ++ map (dir: "/var/lib/idr-sip/gateway/${dir}") denied);
              }) {
              cdrs = ["captures" "recordings/ready"];
              captures = ["cdrs" "recordings/ready"];
              recordings = ["cdrs" "captures" "recordings/.partial"];
            };
          };
          # A changed setting of Kamailio, which a new generation takes.
          specialisation.changed.configuration.system.services.gateway.idr.sip.gateway.protection.banTime = 7200;
        };
      };

      testScript = ''
        ${meshFixture.script}
        import json
        import re
        metrics = "/run/idr-sip-gateway/metrics.prom"
        records = "/var/lib/idr-sip/gateway"

        def app(line):
            return alpha.succeed(inside(f"sh -c \"echo '{line}' | nc -u -w1 127.0.0.1 5600\"", "voice"))

        def provider(line):
            return alpha.succeed(f"echo '{line}' | nc -u -w1 127.0.0.1 5601")

        def count(unit, text):
            return int(alpha.succeed(f"journalctl -u {unit} | grep -c '{text}' || true").strip())

        # A call that one side makes and, after a few seconds of their tones,
        # ends.
        def talk(call, end):
            established = {unit: count(unit, "Call established") for unit in ["voice", "provider"]}
            terminated = {unit: count(unit, "terminated") for unit in ["voice", "provider"]}
            call()
            for unit in ["voice", "provider"]:
                alpha.wait_until_succeeds(f"test $(journalctl -u {unit} | grep -c 'Call established') -gt {established[unit]}", timeout=30)
            alpha.sleep(4)
            end()
            for unit in ["voice", "provider"]:
                alpha.wait_until_succeeds(f"test $(journalctl -u {unit} | grep -c terminated) -gt {terminated[unit]}", timeout=30)

        s3 = "AWS_ACCESS_KEY_ID=records AWS_SECRET_ACCESS_KEY=records-secret AWS_DEFAULT_REGION=us-east-1 aws --endpoint-url http://127.0.0.1:9000 s3"

        # The objects of a prefix of the bucket, under the gateway's host and
        # unit, downloaded.
        def download(prefix):
            # Nothing yet, until the first upload.
            alpha.execute(f"rm -rf /tmp/s3/{prefix} && mkdir -p /tmp/s3/{prefix} && {s3} cp --recursive s3://records/{prefix}/beta/gateway/ /tmp/s3/{prefix}/")
            return f"/tmp/s3/{prefix}"

        def cdrs():
            directory = download("cdrs")
            lines = alpha.succeed(f"find {directory} -type f -name '*.jsonl' -exec cat {{}} +").splitlines()
            return [json.loads(line) for line in lines if line.strip()]

        def by_called(records, number):
            return [record for record in records if record.get("called") == number]

        setup_mesh()
        alpha.succeed("systemctl start s3.service provider.service voice.service")
        beta.succeed("systemctl start gateway.service")
        wait_registered(alpha, "voice")
        wait_registered(beta, "gateway")
        beta.wait_until_succeeds(f"grep -q '^idr_sip_instances_healthy{{gateway=\"gateway\",application=\"${voiceId}\"}} 1' {metrics}", timeout=90)
        # Kamailio takes rtpengine for gone for up to a minute when it starts
        # before rtpengine answers; a ping finds it.
        beta.wait_until_succeeds("test $(${lib.getExe' top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.kamailio "kamcmd"} -s unix:/run/idr-sip-gateway/kamailio.ctl rtpengine.ping all | grep -c success) -gt 0", timeout=60)
        alpha.wait_for_open_port(9000)
        alpha.succeed(f"{s3} mb s3://records")

        with subtest("the gateway, recorders and uploaders use distinct dynamic users"):
            beta.succeed("test ! -e /run/idr-sip-gateway/secrets/sip-upload")
            units = ["gateway", "gateway-capture", "gateway-recording", "gateway-upload-cdrs", "gateway-upload-captures", "gateway-upload-recordings"]
            services = " ".join(f"{unit}.service" for unit in units)
            users = beta.succeed(f"systemctl show -p User --value {services}").split()
            assert len(set(users)) == len(units), users
            assert beta.succeed(f"systemctl show -p DynamicUser --value {services}").split() == ["yes"] * len(units)

        with subtest("calls through a trunk that records them, in both directions"):
            talk(lambda: app("/dial sip:+4930555@carrier.test"), lambda: app("/hangup"))
            talk(lambda: provider("/dial sip:+4930111@192.168.1.2"), lambda: provider("/hangup"))

        with subtest("a call that a new Kamailio takes over and ends"):
            generations = "/run/idr-sip-gateway/generations.json"
            slot = beta.succeed(f"jq -r '.content[0].slot' {generations}").strip()
            old_pid_file = f"/run/idr-sip-gateway/kamailio-{slot}/kamailio.pid"
            old_pid = int(beta.succeed(f"cat {old_pid_file}"))
            def switch():
                beta.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test", timeout=180)
                beta.wait_until_succeeds(f"jq -e 'any(.content[]; .state == \"current\" and .slot != {slot})' {generations}", timeout=60)
                provider("/hangup")
            talk(lambda: provider("/dial sip:+4930112@192.168.1.2"), switch)

        with subtest("a recorded call goes on in a new recording when rtpengine is replaced"):
            current = "/run/idr-sip-gateway-rtpengine/current.json"
            # Only rtpengine and the recording daemon read its spool.
            assert beta.succeed("stat -c %a /run/idr-sip-gateway-rtpengine/recordings").strip() == "750"
            def handover():
                database = beta.succeed(f"jq -r .content.database {current}").strip()
                beta.succeed("systemctl reload gateway-rtpengine.service", timeout=120)
                beta.succeed(f"jq -e '.content.database != {database}' {current}")
                alpha.sleep(4)
                provider("/hangup")
            talk(lambda: provider("/dial sip:+4930113@192.168.1.2"), handover)

        with subtest("HTTP to the gateway's Kamailio is not captured"):
            netns = "nsenter --net=/run/idr-mesh-netns/gateway/namespace "
            current = int(beta.succeed("jq -r '.content[] | select(.state == \"current\") | .slot' /run/idr-sip-gateway/generations.json").strip())
            address = beta.succeed(netns + "ip -6 -json address show dev idr-mesh | jq -r '[.[0].addr_info[] | select(.scope == \"global\")][0].local'").strip()
            answer = beta.succeed(netns + f"curl -s -o /dev/null -w '%{{http_code}}' -g -X POST -H 'Cookie: idr-marker-cookie' --data idr-marker-body 'http://[{address}]:{64919 + 10 * current}/RPC2'").strip()
            assert answer == "404", answer

        with subtest("a call that the provider does not answer"):
            alpha.succeed("systemctl stop provider.service")
            # The gateway gives up after eight seconds without an answer; baresip
            # shows it in color, which journalctl prints with --all only.
            app("/dial sip:+4930556@carrier.test")
            alpha.wait_until_succeeds("test $(journalctl --all -u voice | grep -c '+4930556@carrier.test: session closed: 408') -gt 0", timeout=30)
            alpha.succeed("systemctl start provider.service")

        numbers = ["+4930555", "+4930111", "+4930112", "+4930113", "+4930556"]
        answered = ["+4930555", "+4930111", "+4930112", "+4930113"]

        # The SIP messages of the captures in S3, each as tcpdump prints it.
        def messages():
            directory = download("captures")
            sip = alpha.succeed(f"find {directory} -type f -name 'sip-*.pcap'").split()
            text = "".join(alpha.succeed(f"tcpdump -r {name} -A -n 2>/dev/null || true") for name in sip)
            return re.split(r"\n(?=\d\d:\d\d:\d\d\.\d+ )", text)

        def call_id(message):
            found = re.search(r"Call-ID: *([0-9A-Za-z]+)", message)
            return found.group(1) if found else None

        # The Call-ID of each call, by its called number, from its INVITEs.
        def call_ids(found):
            ids = {}
            for number in numbers:
                ids[number] = {call_id(message) for message in found if f"INVITE sip:{number}@" in message} - {None}
            return ids

        with subtest("the captures in S3 have each call's SIP messages, and the calls' media"):
            def complete():
                found = messages()
                ids = call_ids(found)
                if not all(len(ids[number]) == 1 for number in numbers):
                    return False
                ended = {call_id(message) for message in found if re.search(r"(^|\n|\.)BYE sip:", message)}
                return all(next(iter(ids[number])) in ended for number in answered)
            retry(lambda _: complete(), timeout_seconds=120)
            ids = {number: next(iter(found)) for number, found in call_ids(messages()).items()}
            assert len(set(ids.values())) == len(numbers), ids
            # Only SIP: no HTTP, as the request before the last call was.
            assert not any("idr-marker" in message or re.search(r"(GET|POST) /[^ ]* HTTP/1", message) for message in messages())
            media = alpha.succeed(f"find {download('captures')} -type f -name 'media-*.pcap'").split()
            found = sum(int(alpha.succeed(f"tcpdump -T rtp -r {name} -n 2>/dev/null | grep -c udp/rtp || true").strip()) for name in media)
            assert found > 500, found

        with subtest("each call has exactly one CDR in S3"):
            # Once the gateway has uploaded all of them.
            beta.wait_until_succeeds(f"test $(find {records}/cdrs -type f -size +0c | wc -l) -eq 0", timeout=120)
            found = cdrs()
            assert sorted(record["callId"] for record in found) == sorted(ids.values()), (found, ids)
            for number in numbers:
                assert [record["callId"] for record in by_called(found, number)] == [ids[number]], (number, found)
            outbound = by_called(found, "+4930555")[0]
            assert outbound["direction"] == "outbound" and outbound["trunk"] == "carrier" and outbound["clients"] is None and outbound["user"] is None, outbound
            assert outbound["application"] == "${voiceId}" and outbound["caller"] == "app" and outbound["gateway"] == "beta", outbound
            assert outbound["status"] == 200 and outbound["endedBy"] == "application" and outbound["reason"] == "bye", outbound
            assert outbound["start"] <= outbound["answer"] <= outbound["end"] and outbound["duration"] >= 3, outbound
            inbound = by_called(found, "+4930111")[0]
            assert inbound["direction"] == "inbound" and inbound["trunk"] == "carrier" and inbound["caller"] == "provider", inbound
            assert inbound["status"] == 200 and inbound["endedBy"] == "public" and inbound["reason"] == "bye", inbound
            for number in ["+4930112", "+4930113"]:
                record = by_called(found, number)[0]
                assert record["status"] == 200 and record["endedBy"] == "public" and record["duration"] >= 3, record
            failed = by_called(found, "+4930556")[0]
            assert failed["status"] == 408 and failed["answer"] is None and failed["endedBy"] == "gateway" and failed["reason"] == "timeout", failed

        with subtest("the retired Kamailio finishes CDR cleanup"):
            beta.wait_until_succeeds(f"test ! -e /proc/{old_pid}", timeout=120)
            # Kamailio removes its PID file only after all module destructors return.
            beta.succeed(f"test ! -e {old_pid_file}")

        with subtest("the recordings in S3 have the provider in the first channel and the application in the second"):
            def recordings():
                directory = download("recordings")
                return alpha.succeed(f"find {directory} -type f -name '*.wav'").split()
            # Two for the call of rtpengine's replacement.
            retry(lambda _: len([name for name in recordings() if "4930556" not in name]) >= 5, timeout_seconds=120)
            files = recordings()
            for direction, number, parts in [("outbound", "4930555", 1), ("inbound", "4930111", 1), ("inbound", "4930112", 1), ("inbound", "4930113", 2)]:
                matching = [name for name in files if f"/{direction}/%2B{number}-" in name and name.endswith(f"-{ids['+' + number]}-mix.wav")]
                assert len(matching) == parts, (direction, number, files)
                for wav in matching:
                    assert alpha.succeed(f"soxi -c {wav}").strip() == "2", wav
                    for channel, tone in [(1, 400), (2, 1000)]:
                        frequency = int(alpha.succeed(f"sox {wav} -n remix {channel} stat 2>&1 | awk '/Rough/ {{print $3}}'").strip())
                        assert abs(frequency - tone) < tone * 0.1, (wav, channel, frequency)
            # What went to S3 left the gateway.
            beta.wait_until_succeeds(f"test $(find {records}/recordings -name '*.wav' | wc -l) -eq 0", timeout=60)

        with subtest("the recorder recovers audio left by a different UID"):
            partial = f"{records}/recordings/.partial/inbound"
            beta.succeed(f"sox -n -r 8000 -c 2 {partial}/recovered.wav synth 1 sine 1000")
            beta.succeed(f"head -c 4096 /dev/urandom > {partial}/broken.wav")
            beta.succeed(f"chgrp --reference={partial} {partial}/*.wav && chown -R 65534 {partial}")
            beta.succeed("systemctl restart gateway-recording.service && systemctl start gateway-upload-recordings.service")
            alpha.wait_until_succeeds(f"{s3} ls s3://records/recordings/beta/gateway/inbound/recovered.wav | grep -q recovered.wav", timeout=60)
            beta.succeed(f"test -e {records}/recordings/.unrepaired/inbound/broken.wav")
            journal = beta.succeed("journalctl -u gateway-recording.service -o cat")
            assert "ffmpeg on /run/idr-sip/recordings/.partial/inbound/broken.wav: " in journal, journal
            assert ".partial/inbound/broken.wav was not repaired and goes to .unrepaired/inbound/broken.wav" in journal, journal

        with subtest("the gateway keeps room on its filesystem: its oldest records go, unfinished recordings stay"):
            # Records that S3 does not take, as while it is down.
            alpha.succeed("systemctl stop s3.service")
            old = [f"{records}/cdrs/old.jsonl", f"{records}/recordings/ready/old-mix.wav"]
            unfinished = f"{records}/recordings/.partial/unfinished-mix.wav"
            for name in [*old, unfinished]:
                beta.succeed(f"head -c 4096 /dev/urandom > {name} && touch -d '2 hours ago' {name}")
            # Less than the 10% that the gateway keeps free.
            size, available = map(int, beta.succeed(f"df --output=size,avail --block-size=1 {records} | tail -1").split())
            beta.succeed(f"fallocate -l {available - size // 20} /var/lib/filler")
            beta.wait_until_succeeds(" && ".join(f"test ! -e {name}" for name in old), timeout=60)
            beta.succeed(f"test -e {unfinished}")
            beta.succeed(f"journalctl -u gateway.service | grep -q 'less than 10% free: {records}/cdrs/old.jsonl goes'")
            beta.wait_until_succeeds(f"grep -q '^idr_sip_records_deleted_total{{gateway=\"gateway\"}} [1-9]' {metrics}", timeout=15)
            beta.succeed("rm /var/lib/filler")
      '';
    });
  };
}
