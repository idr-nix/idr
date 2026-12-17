top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    sipp = lib.getExe pkgsLinux.sipp;
    voiceId = "666666666666";
    faxId = "888888888888";
    gatewayId = "777777777777";
    baresipDir = import ./baresip.nix {pkgs = pkgsLinux;};
    # The voice application, on alpha: it answers calls and calls out, and
    # sends and receives DTMF as RFC 4733 events, as baresip always does.
    app = baresipDir {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes";
      control = 5600;
    };
    voice = meshFixture: {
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
        # A provider whose callers and callees send DTMF as in-band tones
        # only.
        trunks.provider = {
          host = "192.168.1.1";
          port = 5080;
          domain = "provider.test";
          sources = top.idr-lib.allNetworks;
          numbers = ["+4930111"];
          dtmf = "inband";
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
    # The fax application, on alpha, which does audio fax only: SIPp
    # scenarios that the test runs in its network namespace. Its health
    # check is its main process.
    health = pkgsLinux.writeTextDir "health" "ok\n";
    fax = meshFixture: {
      imports = [top.self.modules.service.sip];
      idr.mesh.id = faxId;
      # The stand-ins also send SIP from other ports than the application's,
      # where the gateway's later answers reach them.
      idr.mesh.firewall.input = "udp dport 5062-5099 accept";
      # The stand-ins' media ports: those of sipp, LiveKit and baresip.
      idr.sip.mediaPorts = {
        from = 6000;
        to = 40999;
      };
      idr.sip = {
        health = {
          port = 8080;
          path = "/health";
        };
        pings = false;
        gateways.main = {
          id = gatewayId;
          psk.exec = "printf %s ${meshFixture.psk}";
          # The same provider, which switches calls to T.38.
          trunks.provider = {
            host = "192.168.1.1";
            domain = "provider.test";
            sources = top.idr-lib.allNetworks;
            direction = "inbound";
            numbers = ["+4930333"];
          };
        };
      };
      process.argv = [(lib.getExe pkgsLinux.busybox) "httpd" "-f" "-p" "[::]:8080" "-h" health];
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
    # The provider's audio, PCMA, from SIPp's examples.
    withAudio = name: file: pkgsLinux.writeText name (builtins.replaceStrings ["[pcap]"] ["${pkgsLinux.sipp.src}/pcap/g711a.pcap"] (builtins.readFile file));
    faxUac = withAudio "fax-uac.xml" ./fax-uac.xml;
    faxRefusedUac = withAudio "fax-refused-uac.xml" ./fax-refused-uac.xml;
  in {
    checks.sip-media = assert import ./evaluation.nix {
      inherit top lib;
      inherit (pkgsLinux.stdenv.hostPlatform) system;
    };
      pkgs.testers.runNixOSTest ({meshFixture, ...}: {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        name = "sip-media";

        defaults = {
          environment.systemPackages = [pkgsLinux.sipp pkgsLinux.tcpdump pkgsLinux.netcat-openbsd pkgsLinux.iproute2];
          networking.firewall.filterForward = true;
        };

        nodes = {
          # The provider's callers and callees, and the applications.
          alpha = {
            networking.firewall.trustedInterfaces = ["eth1"];
            system.services.voice = voice meshFixture;
            system.services.fax = fax meshFixture;
          };
          beta = {nodes, ...}: {
            idr.network.physical.enable = true;
            # Internet access from the mesh needs a name server, which nothing
            # asks here: the provider has an address.
            idr.network.dns.nameservers = ["192.168.1.1"];
            system.services.gateway = {
              imports = [
                top.self.modules.service.sip-gateway
                nodes.alpha.system.services.voice.idr.sip.gateways.main.module
                nodes.alpha.system.services.fax.idr.sip.gateways.main.module
              ];
              idr.mesh.id = gatewayId;
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            specialisation.media-timeout.configuration.system.services.gateway.idr.sip.gateway.rtpengine.settings.rtpengine.timeout = 240;
          };
        };

        testScript = ''
          ${meshFixture.script}
          import re
          metrics = "/run/idr-sip-gateway/metrics.prom"

          def command(line):
              return alpha.succeed(inside(f"sh -c \"echo '{line}' | nc -u -w1 127.0.0.1 5600\"", "voice"))

          # A key of the application's keypad, which it sends as an RFC 4733
          # event until it releases the key a quarter of a second later.
          def key(digit):
              alpha.succeed(inside(f"sh -c \"printf {digit} | nc -u -w1 127.0.0.1 5600\"", "voice"))

          # The application's log lines with a text, and waiting for more.
          def lines(text):
              return f"journalctl -a -u voice | grep -c \"{text}\""

          def count(text):
              return int(alpha.succeed(lines(text) + " || true").strip())

          def more(text, before, timeout=30):
              alpha.wait_until_succeeds(f"test $({lines(text)}) -gt {before}", timeout=timeout)

          established = "Call established"

          # An RFC 4733 event that the application got.
          def event(digit):
              return f"received in-band DTMF event: '{digit}' (end=0)"

          # The application sends a digit as an event, which reaches the
          # provider as a tone; the provider echoes it, and the application
          # gets it back as an event, from the tone.
          def round_trip(digit):
              had = count(event(digit))
              key(digit)
              more(event(digit), had, timeout=10)

          def run(unit, command, seconds=60):
              alpha.succeed(f"systemd-run --unit={unit} {command} -timeout {seconds} -timeout_error -trace_err -nostdin -aa")

          def succeeded(unit):
              alpha.wait_until_fails(f"systemctl is-active {unit}", timeout=90)
              assert alpha.succeed(f"systemctl show {unit} --property=Result --value").strip() == "success", unit

          def capture(name, run):
              alpha.succeed(f"systemd-run --unit=capture-{name} {run} -w /tmp/{name}.pcap udp")
              alpha.sleep(1)

          def captured(name):
              alpha.succeed(f"systemctl stop capture-{name}")

          # RTP packets of a capture by payload type, as tcpdump shows them
          # ("c0" for PCMU).
          def payload_types(pcap, expression):
              shown = alpha.succeed(f"tcpdump -T rtp -r {pcap} -n '{expression}' 2>/dev/null | grep -o 'udp/rtp [0-9]* c[0-9]*' | awk '{{print $3}}' | sort | uniq -c || true")
              return {kind: int(n) for n, kind in (line.split() for line in shown.strip().splitlines())}

          # The SIP messages of a capture, with when they were sent, and when
          # the first with all of some texts was.
          def messages(pcap):
              shown = alpha.succeed(f"tcpdump -tt -n -A -r {pcap} 'udp port 5060 or udp portrange 5070-5080' 2>/dev/null")
              found: list[tuple[float, str]] = []
              for line in shown.splitlines():
                  start = re.match(r"^(\d+\.\d+) ", line)
                  if start:
                      found.append((float(start.group(1)), ""))
                  elif found:
                      timestamp, text = found[-1]
                      found[-1] = (timestamp, text + line + "\n")
              return found

          def sent(found, *texts, after=0):
              return next(time for time, text in found if time > after and all(part in text for part in texts))

          # UDP packets of a capture between two times.
          def packets_between(pcap, expression, start, end=float("inf")):
              shown = alpha.succeed(f"tcpdump -tt -n -r {pcap} '{expression}' 2>/dev/null")
              return sum(1 for line in shown.splitlines() if start < float(line.split()[0]) < end)

          public = "/run/current-system/sw/bin/tcpdump -i eth1"
          fax_namespace = "/run/idr-mesh-netns/fax/namespace"
          faxed = f"nsenter --net={fax_namespace} "

          setup_mesh()
          alpha.succeed("systemctl start voice.service fax.service")
          beta.succeed("systemctl start gateway.service")
          wait_registered(alpha, "voice")
          wait_registered(alpha, "fax")
          wait_registered(beta, "gateway")
          for application in ["${voiceId}", "${faxId}"]:
              beta.wait_until_succeeds(f"grep -q '^idr_sip_instances_healthy{{gateway=\"gateway\",application=\"{application}\"}} 1' {metrics}", timeout=90)
          fax_address = alpha.succeed(faxed + "ip -6 -o address show dev idr-mesh scope global | awk '{print $4}' | cut -d/ -f1 | head -1").strip()
          assert ":" in fax_address, fax_address
          # Kamailio's shared memory, which an alert watches.
          beta.wait_until_succeeds(f"grep -q '^idr_sip_kamailio_up{{gateway=\"gateway\",slot=\"0\",state=\"current\"}} 1' {metrics} && grep -q '^idr_sip_kamailio_shared_memory_used_bytes{{gateway=\"gateway\",slot=\"0\",' {metrics}", timeout=30)
          memory = {kind: int(beta.succeed(f"grep '^idr_sip_kamailio_shared_memory_{kind}{{gateway=\"gateway\",slot=\"0\",state=\"current\"}} ' {metrics} | cut -d' ' -f2").strip()) for kind in ["bytes", "used_bytes"]}
          assert 0 < memory["used_bytes"] < memory["bytes"], memory

          current = "/run/idr-sip-gateway-rtpengine/current.json"

          def media_timeout():
              database = int(beta.succeed(f"jq -e .content.database {current}"))
              return beta.succeed(inside(f"sh -c 'echo list timeout | nc -w2 127.0.0.1 {9900 + database}'", "gateway")).strip()

          assert media_timeout() == "TIMEOUT=60"

          with subtest("a caller with in-band DTMF gets the application's DTMF as tones, and the application gets the caller's tones as events, also after rtpengine's replacement"):
              capture("caller", public)
              before = count(established)
              run("caller", "${sipp} -sf ${./inband-uac.xml} 192.168.1.2 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5070 -mi 192.168.1.1 -mp 6000 -rtp_echo -m 1", 120)
              more(established, before)
              alpha.sleep(1)
              round_trip(5)
              # Another rtpengine takes the call over, and goes on converting.
              replaced = beta.succeed(f"jq -e .content.pid {current}").strip()
              beta.succeed("/run/booted-system/specialisation/media-timeout/bin/switch-to-configuration test", timeout=180)
              beta.wait_until_succeeds(f"pid=$(jq -e .content.pid {current}) && test \"$pid\" != {replaced} && kill -0 \"$pid\"", timeout=30)
              beta.fail(f"kill -0 {replaced}")
              assert media_timeout() == "TIMEOUT=240"
              round_trip(8)
              command("/hangup")
              succeeded("caller")
              captured("caller")
              # Only PCMU went to the caller, no events.
              sent_types = payload_types("/tmp/caller.pcap", "src host 192.168.1.2 and dst host 192.168.1.1 and dst port 6000")
              assert list(sent_types) == ["c0"] and sent_types["c0"] > 200, sent_types

          with subtest("a callee with in-band DTMF gets the application's DTMF as tones, and the application gets the callee's tones as events"):
              capture("callee", public)
              run("callee", "${sipp} -sf ${./inband-uas.xml} -i 192.168.1.1 -p 5080 -mi 192.168.1.1 -mp 6100 -rtp_echo -m 1")
              before = count(established)
              command("/dial sip:+4930222@provider.test")
              more(established, before)
              alpha.sleep(1)
              round_trip(7)
              command("/hangup")
              succeeded("callee")
              captured("callee")
              sent_types = payload_types("/tmp/callee.pcap", "src host 192.168.1.2 and dst host 192.168.1.1 and dst port 6100")
              assert list(sent_types) == ["c0"] and sent_types["c0"] > 50, sent_types

          app_sipp = f"{faxed}${sipp} -i {fax_address} -p 5060 -mi {fax_address} -mp 6400 -rtp_echo -m 1"

          with subtest("the provider's T.38 re-INVITE reaches an audio-only application as audio and gets T.38, a re-INVITE of the application keeps T.38 for the provider, and the call goes back to audio"):
              capture("fax-public", public)
              capture("fax-mesh", f"{faxed}/run/current-system/sw/bin/tcpdump -i any")
              run("fax-app", f"{app_sipp} -sf ${./fax-uas.xml}")
              alpha.sleep(1)
              # The provider sends no media until the call is audio again.
              run("fax-caller", "${sipp} -sf ${faxUac} 192.168.1.2 -s +4930333 -key to +4930333 -i 192.168.1.1 -p 5072 -mi 192.168.1.1 -mp 6200 -m 1")
              succeeded("fax-caller")
              succeeded("fax-app")
              captured("fax-public")
              captured("fax-mesh")
              mesh = messages("/tmp/fax-mesh.pcap")
              # The application got the switch with an active audio stream and
              # no T.38; the provider required T.38 in the answer to it, and in
              # the application's re-INVITE.
              switch = next(text for time, text in mesh if "INVITE sip:" in text and "CSeq: 2 INVITE" in text)
              assert re.search(r"^m=audio [1-9][0-9]* RTP/AVP", switch, re.M) and "m=image" not in switch, switch
              answered = sent(mesh, "SIP/2.0 200", "CSeq: 2 INVITE")
              refresh = sent(mesh, "INVITE sip:", "CSeq: 1 INVITE", after=answered)
              refreshed = sent(mesh, "SIP/2.0 200", "CSeq: 1 INVITE", after=refresh)
              back = sent(mesh, "INVITE sip:", "CSeq: 3 INVITE")
              # The T.38 gateway's audio reached the application's port before
              # the application's re-INVITE and after it, as the provider sent
              # none.
              for start, end in [(answered, refresh), (refreshed, back)]:
                  gateway = packets_between("/tmp/fax-mesh.pcap", "udp dst port 6400", start, end)
                  assert gateway > 50, (start, end, gateway)
              # Back in audio, the provider's audio and the application's echo
              # of it went through.
              public_messages = messages("/tmp/fax-public.pcap")
              audio = sent(public_messages, "SIP/2.0 200", "CSeq: 3 INVITE")
              echoed = packets_between("/tmp/fax-public.pcap", "src host 192.168.1.2 and udp dst port 6200", audio)
              assert echoed > 100, echoed

          with subtest("after an application refuses the provider's T.38 re-INVITE, the call's audio goes on"):
              capture("refused", public)
              run("refused-app", f"{app_sipp} -sf ${./fax-refused-uas.xml}")
              alpha.sleep(1)
              run("refused", "${sipp} -sf ${faxRefusedUac} 192.168.1.2 -s +4930333 -key to +4930333 -i 192.168.1.1 -p 5074 -mi 192.168.1.1 -mp 6300 -m 1")
              succeeded("refused")
              succeeded("refused-app")
              captured("refused")
              refused = sent(messages("/tmp/refused.pcap"), "SIP/2.0 488", "CSeq: 2 INVITE")
              echoed = packets_between("/tmp/refused.pcap", "src host 192.168.1.2 and udp dst port 6300", refused)
              assert echoed > 100, echoed
              beta.succeed("journalctl -t kamailio | grep -q 'goes back to its media before the refused T.38 offer'")

          with subtest("a call with a body of several parts keeps them, with the SDP that the gateway rewrote"):
              run("multipart-app", f"{faxed}${sipp} -sn uas -i {fax_address} -p 5060 -mi {fax_address} -mp 6400 -m 1 -trace_msg -message_file /tmp/multipart.log")
              alpha.sleep(1)
              run("multipart", "${sipp} -sf ${./multipart-uac.xml} 192.168.1.2 -s +4930333 -key to +4930333 -i 192.168.1.1 -p 5076 -mi 192.168.1.1 -mp 6500 -m 1")
              succeeded("multipart")
              succeeded("multipart-app")
              invite = alpha.succeed("cat /tmp/multipart.log")
              assert "multipart/mixed" in invite and "application/pidf+xml" in invite and "--idr-boundary--" in invite, invite
              assert re.search(r"^c=IN IP6 [0-9a-f:]+", invite, re.M) and "c=IN IP4" not in invite, invite
        '';
      });
  };
}
