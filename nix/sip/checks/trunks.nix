top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    sipp = lib.getExe pkgsLinux.sipp;
    voiceId = "444444444444";
    gatewayId = "555555555555";
    baresipDir = import ./baresip.nix {pkgs = pkgsLinux;};
    # The application's certificate for SIP over TLS, which the gateway does not
    # check: the mesh authenticates both.
    appCertificate = pkgsLinux.runCommand "app.pem" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout key.pem -out cert.pem -days 36500 -subj /CN=voice
      cat cert.pem key.pem > $out
    '';
    # The application, on both machines: it answers calls over TLS with SRTP
    # keys in the SDP, and calls out.
    app = baresipDir {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes;mediaenc=srtp-mand";
      control = 5600;
      # Its calls do not hold each other.
      extra = "sip_certificate ${appCertificate}\nsip_verify_server no\nmodule srtp.so\ncall_hold_other_calls no";
    };
    health = pkgsLinux.writeTextDir "health" "ok\n";
    kamcmd = "${top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.kamailio}/bin/kamcmd -s unix:/run/idr-sip-gateway/kamailio.ctl";
    # Calls to [service]@[domain]: a phone's, and the application's with
    # SRTP keys in the SDP, as its media has them.
    callerCalls = builtins.readFile ./provider-uac.xml;
    phoneCalls = builtins.replaceStrings ["INVITE sip:[service]@[remote_ip]:[remote_port]" "To: <sip:[to]@[remote_ip]:[remote_port]>"] ["INVITE sip:[service]@[domain]" "To: <sip:[service]@[domain]>"] callerCalls;
    appCalls = builtins.replaceStrings ["RTP/AVP 0 101" "a=rtpmap:101 telephone-event/8000"] ["RTP/SAVP 0 101" "a=rtpmap:101 telephone-event/8000\n      a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:WVNfX19zZW1jdGwgKCkgewkyMjA7fQp9CnVubGVz"] phoneCalls;
    # The application's call with another number in To.
    otherTo = builtins.replaceStrings ["To: <sip:[service]@[domain]>"] ["To: <sip:[to]@[domain]>"] appCalls;
    # The application's call, in which it transfers the callee to [refer].
    appRefer = pkgsLinux.writeText "app-refer.xml" (builtins.replaceStrings ["  <pause />" "CSeq: 2 BYE"] [
        ''
          <pause />
            <send retrans="500">
              <![CDATA[
                REFER [next_url] SIP/2.0
                Via: SIP/2.0/[transport] [local_ip]:[local_port];branch=[branch]
                From: provider <sip:provider@[local_ip]:[local_port]>;tag=[pid]SIPpTag00[call_number]
                [last_To:]
                [routes]
                Call-ID: [call_id]
                CSeq: 2 REFER
                Contact: <sip:provider@[local_ip]:[local_port]>
                Refer-To: <sip:[refer]@[domain]>
                Max-Forwards: 70
                Content-Length: 0
              ]]>
            </send>
            <recv response="403" />''
        "CSeq: 3 BYE"
      ]
      appCalls);
    phoneUac = pkgsLinux.writeText "phone-uac.xml" phoneCalls;
    # A phone's call with credentials of no user of the gateway's.
    forgedUac = pkgsLinux.writeText "forged-uac.xml" (builtins.replaceStrings ["CSeq: 1 INVITE"] ["CSeq: 1 INVITE\n      Proxy-Authorization: Digest username=\"mallory\", realm=\"[domain]\", nonce=\"0\", uri=\"sip:[service]@[domain]\", response=\"00000000000000000000000000000000\""] phoneCalls);
    appUac = pkgsLinux.writeText "app-uac.xml" appCalls;
    # A provider's OPTIONS to the gateway, which answers with a code.
    options = code:
      pkgsLinux.writeText "options-${code}.xml" ''
        <?xml version="1.0" encoding="ISO-8859-1" ?>
        <scenario name="options">
          <send>
            <![CDATA[
              OPTIONS sip:[remote_ip]:[remote_port] SIP/2.0
              Via: SIP/2.0/[transport] [local_ip]:[local_port];branch=[branch]
              Max-Forwards: 70
              From: <sip:carrier@[local_ip]:[local_port]>;tag=[pid]SIPpTag[call_number]
              To: <sip:[remote_ip]:[remote_port]>
              Call-ID: [call_id]
              CSeq: 1 OPTIONS
              Contact: <sip:carrier@[local_ip]:[local_port]>
              Content-Length: 0

            ]]>
          </send>
          <recv response="${code}" />
        </scenario>
      '';
    # A call that the gateway refuses with a code, which ends the scenario.
    refused = calls: code:
      pkgsLinux.writeText "refused-${code}.xml" (lib.head (lib.splitString "  <recv response=\"100\"" calls)
        + ''
            <recv response="100" optional="true" />
            <recv response="${code}" />
          </scenario>
        '');
    # The carrier's callee, a phone behind it.
    callee = baresipDir {
      listen = "192.168.1.1:5090";
      account = "<sip:callee@192.168.1.1>;regint=0;answermode=auto;catchall=yes";
      control = 5601;
    };
    # A carrier's server, as the carrier's DNS names two of them by SRV
    # records of edge.carrier.example, which has no address: it challenges the gateway's
    # calls and passes them to the callee, and passes its callers' calls to
    # the gateway.
    carrier = pkgsLinux.writeText "carrier.cfg" ''
      #!KAMAILIO
      debug=2
      log_stderror=yes
      children=2
      mpath="${pkgsLinux.kamailio}/lib/kamailio/modules/"
      loadmodule "tm.so"
      loadmodule "sl.so"
      loadmodule "rr.so"
      loadmodule "pv.so"
      loadmodule "maxfwd.so"
      loadmodule "siputils.so"
      loadmodule "textops.so"
      loadmodule "xlog.so"
      loadmodule "auth.so"

      request_route {
        if (!mf_process_maxfwd_header("10")) {
          sl_send_reply("483", "Too Many Hops");
          exit;
        }
        if (has_totag()) {
          # A number whose calls the carrier challenges inside the dialog
          # only.
          if ($tU == "+4930558" && is_method("INVITE|BYE")) {
            if (is_method("INVITE") && (!pv_auth_check("carrier.test", "trunk-secret", "0", "0") || $au != "gateway-account")) {
              xlog("L_INFO", "carrier: in-dialog INVITE challenged with CSeq $cs\n");
              auth_challenge("carrier.test", "0");
              exit;
            }
            consume_credentials();
            xlog("L_INFO", "carrier: in-dialog $rm with CSeq $cs\n");
          }
          if (loose_route()) {
            if (is_method("ACK")) {
              xlog("L_INFO", "carrier: ACK with CSeq $cs\n");
            }
            t_relay();
          } else if (is_method("ACK")) {
            t_check_trans();
          }
          exit;
        }
        if (is_method("CANCEL")) {
          if (t_check_trans()) {
            t_relay();
          }
          exit;
        }
        if (!is_method("INVITE")) {
          sl_send_reply("200", "OK");
          exit;
        }
        record_route();
        if ($si == "192.168.1.2") {
          # A number whose calls the first server ignores, while it answers
          # OPTIONS.
          if ($rU == "+4930556" && $Rp == 5080) {
            exit;
          }
          if ($rU != "+4930558" && (!pv_auth_check("carrier.test", "trunk-secret", "0", "0") || $au != "gateway-account")) {
            xlog("L_INFO", "carrier: $rU challenged with CSeq $cs\n");
            auth_challenge("carrier.test", "0");
            exit;
          }
          consume_credentials();
          xlog("L_INFO", "provider Request-URI host $rd on $Ri:$Rp\n");
          xlog("L_INFO", "carrier: $rU from $fU@$fd with CSeq $cs, asserted $ai ($hdrc(P-Asserted-Identity)), preferred $pu\n");
          # A number that the first server has no room for.
          if ($rU == "+4930557" && $Rp == 5080) {
            sl_send_reply("503", "Service Unavailable");
            exit;
          }
          $ru = "sip:" + $rU + "@192.168.1.1:5090";
        } else {
          xlog("L_INFO", "carrier: $rU to the gateway\n");
          $ru = "sip:" + $rU + "@192.168.1.2";
        }
        t_relay();
      }
    '';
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
      idr.mesh.units = ["health"];
      idr.sip = {
        transport = "tls";
        mediaEncryption = ["sdes"];
        health = {
          port = 8080;
          path = "/health";
        };
        maxCalls = 4;
        gateways.main = {
          id = gatewayId;
          psk.exec = "printf %s ${meshFixture.psk}";
          trunks.carrier = {
            host = "edge.carrier.example";
            sources = "auto";
            domain = "carrier.test";
            port = null;
            fromUser = "+4930999";
            requestUriDomain = "voice.customer.example";
            identityDomain = "customer.example";
            numbers = ["+4930111"];
            authentication = {
              username = "gateway-account";
              password.exec = "printf %s trunk-secret";
            };
          };
          # The carrier's numbers of a prefix, through a trunk of one call.
          trunks.limited = {
            host = "edge.carrier.example";
            sources = "auto";
            port = null;
            domain = "limited.test";
            numbers = ["+4930222*"];
            outboundNumbers = ["+4930555"];
            maxCalls = 1;
            authentication = {
              username = "gateway-account";
              password.exec = "printf %s trunk-secret";
            };
          };
          # Phones of one call at a time.
          clients.phones = {
            domain = "phones.test";
            sources = top.idr-lib.allNetworks;
            maxCalls = 1;
          };
          # Phones whose users authenticate.
          clients.staff = {
            domain = "staff.test";
            sources = top.idr-lib.allNetworks;
            authentication.users.alice.password.exec = "printf %s alice-secret";
          };
          clients.closed = {
            domain = "closed.test";
            sources = [];
          };
        };
      };
      process.argv = [(lib.getExe pkgsLinux.baresip) "-f" app];
      systemd.service = {
        imports = [(import ./mesh-address.nix {pkgs = pkgsLinux;})];
        wantedBy = lib.mkOverride 900 [];
        wants = ["voice-health.service"];
        serviceConfig = {
          DynamicUser = true;
          WorkingDirectory = "/tmp";
          Restart = "always";
          RestartSec = 2;
        };
      };
      systemd.services.health = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig = {
          DynamicUser = true;
          ExecStart = "${lib.getExe pkgsLinux.busybox} httpd -f -p [::]:8080 -h ${health}";
        };
      };
    };
    # Two checks of the same machines, as one would take longer than five
    # minutes: calls through the carrier, and calls across Kamailio
    # replacements.
    main = ''
      with subtest("the carrier's calls go to a healthy instance of the application, over TLS with SRTP"):
          # With no calls, the gateway gives a call to the first instance.
          call(2)
          took = [machine for machine in [alpha, beta] if established(machine) == 1]
          assert len(took) == 1, [established(machine) for machine in [alpha, beta]]
          first = took[0]
          other = beta if first == alpha else alpha
          # Without its health, the other one takes the next calls, which
          # it would not with it.
          first.succeed("systemctl stop voice-health.service")
          beta.wait_until_succeeds(healthy(1), timeout=60)
          call(2)
          assert established(first) == 1 and established(other) == 1, (established(first), established(other))
          capture(alpha, "public", "/run/current-system/sw/bin/tcpdump -i eth1")
          capture(other, "mesh", "nsenter --net=/run/idr-mesh-netns/voice/namespace /run/current-system/sw/bin/tcpdump -i any")
          call(8)
          alpha.succeed("systemctl stop capture-public")
          other.succeed("systemctl stop capture-mesh")
          assert established(first) == 1 and established(other) == 2, (established(first), established(other))
          other.succeed("journalctl -u voice | grep -q 'SRTP is Enabled'")
          # The tone of the application and its echo, on both legs: on the
          # public one, at the gateway's media ports.
          for direction in ["src", "dst"]:
              found = packets(alpha, "/tmp/public.pcap", f"host 192.168.1.2 and udp {direction} portrange 20000-29999")
              assert found > 200, (direction, found)
          for direction in ["src", "dst"]:
              found = packets(other, "/tmp/mesh.pcap", f"{direction} portrange 40000-40999")
              assert found > 200, (direction, found)
          first.succeed("systemctl start voice-health.service")
          beta.wait_until_succeeds(healthy(2), timeout=60)

      with subtest("the gateway answers the carrier's OPTIONS while the application has an instance that takes calls, and nobody else's"):
          def ask(scenario, source="192.168.1.1", seconds=10):
              return f"${sipp} -sf {scenario} 192.168.1.2:5060 -i {source} -p 5101 -m 1 -timeout {seconds} -timeout_error -nostdin"
          alpha.succeed(ask("${options "200"}"))
          # An address of no party's gets no answer at all.
          alpha.succeed("ip address add 192.168.1.14/24 dev eth1")
          capture(alpha, "stranger", "/run/current-system/sw/bin/tcpdump -i eth1")
          alpha.fail(ask("${options "200"}", "192.168.1.14", 3))
          alpha.succeed("systemctl stop capture-stranger")
          alpha.succeed("ip address del 192.168.1.14/24 dev eth1")
          sent, answers = (int(alpha.succeed(f"tcpdump -r /tmp/stranger.pcap -n '{expression}' 2>/dev/null | wc -l").strip()) for expression in ["src host 192.168.1.14 and dst host 192.168.1.2", "src host 192.168.1.2 and dst host 192.168.1.14"])
          assert sent > 0 and answers == 0, (sent, answers)
          for machine in [alpha, beta]:
              machine.succeed("systemctl stop voice-health.service")
          beta.wait_until_succeeds(healthy(0), timeout=60)
          alpha.succeed(ask("${options "503"}"))
          for machine in [alpha, beta]:
              machine.succeed("systemctl start voice-health.service")
          beta.wait_until_succeeds(healthy(2), timeout=60)
          alpha.succeed(ask("${options "200"}"))

      with subtest("the application calls out over TLS through the carrier's first server, as the trunk's user, with its caller asserted"):
          # The application's own identities do not go to the carrier.
          for header in ["P-Asserted-Identity", "P-Preferred-Identity"]:
              answer = command(f"/uaaddheader {header}=%3Csip:mallory%40voice.test%3E 0")
              assert "usage" not in answer and "invalid" not in answer, answer
          call_out("carrier1")
          for header in ["P-Asserted-Identity", "P-Preferred-Identity"]:
              command(f"/uarmheader {header} 0")
          alpha.succeed("journalctl -u carrier1 | grep -Fq 'provider Request-URI host voice.customer.example on 192.168.1.1:5080'")
          alpha.succeed("journalctl -u carrier1 | grep -q 'carrier: +4930555 from +4930999@customer.example with CSeq [0-9]*, asserted sip:app@customer.example (1), preferred <null>$'")

      with subtest("the carrier's next server takes the application's calls when the first one does not answer"):
          # After the first server's 8 seconds: it answers the checks, but
          # not the call.
          servers, took = call_out_through("failover", "carrier2", "+4930556")
          assert servers == ["5080", "5082"], servers
          assert took > 8, took

      with subtest("the application's calls skip the carrier's server that the checks find down"):
          alpha.succeed("systemctl stop carrier1.service")
          beta.wait_until_succeeds(checked_more("does not answer"), timeout=60)
          # The gateway's status and metrics tell of it.
          trunk = "application=\"${voiceId}\",trunk=\"carrier\""
          beta.wait_until_succeeds(f"grep -q '^idr_sip_trunk_servers_down{{gateway=\"gateway\",{trunk}}} 1' {metrics}", timeout=30)
          beta.succeed(f"grep -q '^idr_sip_trunk_servers{{gateway=\"gateway\",{trunk}}} 2' {metrics}")
          beta.succeed("jq -e '[.trunks[] | select(.trunk == \"carrier\")] == [{application: \"${voiceId}\", trunk: \"carrier\", servers: [{uri: \"sip:192.168.1.1:5080\", up: false}, {uri: \"sip:192.168.1.1:5082\", up: true}]}]' /run/idr-sip-gateway/status.json")
          servers, took = call_out_through("skip", "carrier2")
          assert servers == ["5082"], servers
          assert took < 8, took

      with subtest("the carrier's next server takes a call that the first one has no room for after its challenge"):
          alpha.succeed("systemctl start carrier1.service")
          alpha.wait_until_succeeds("ss -ulnH 'sport = :5080' | grep -q .", timeout=30)
          # Once a check gets its answer.
          beta.wait_until_succeeds(checked_more("answers again"), timeout=60)
          call_out("carrier2", "+4930557")
          answered = cseqs("carrier1", "carrier: +4930557 from +4930999@customer.example")[-1]
          assert cseqs("carrier1", "carrier: +4930557 challenged")[-1] + 1 == answered, answered
          # The second server gets the CSeq that the first one's challenge
          # raised, and raises it once more with its own, which the call's
          # ACK has too.
          challenged = cseqs("carrier2", "carrier: +4930557 challenged")[-1]
          invite = cseqs("carrier2", "carrier: +4930557 from +4930999@customer.example")[-1]
          ack = cseqs("carrier2", "carrier: ACK")[-1]
          assert (challenged, invite, ack) == (answered, answered + 1, answered + 1), (answered, challenged, invite, ack)

      with subtest("the application's calls go on while the gateway's Valkey does not answer"):
          beta.succeed("systemctl kill --signal=SIGSTOP gateway-valkey.service")
          call_out("carrier1")
          beta.succeed("systemctl kill --signal=SIGCONT gateway-valkey.service")

      with subtest("trunks and client groups take their calls up to their limits, and calls to emergency numbers anyway, also from ignored phones"):
          # A call to a number of the limited trunk's prefix, which is its
          # one call.
          before = calls()
          run("limited", "${sipp} -sf ${./provider-uac.xml} 192.168.1.1:5080 -s +4930222001 -key to +4930222001 -i 192.168.1.1 -p 5076 -m 1 -d 20000")
          retry(lambda _: calls() > before, timeout_seconds=30)
          # The trunk takes no other call, in either direction. The inbound
          # one comes from the carrier's address straight, as the carrier's
          # servers, proxies, pass a 503 on as 500.
          trunk = "refusing a call of t-${voiceId}-limited, which takes 1 at most"
          alpha.succeed("${sipp} -sf ${refused callerCalls "503"} 192.168.1.2:5060 -s +4930222002 -key to +4930222002 -i 192.168.1.1 -p 5077 -m 1 -timeout 10 -timeout_error -nostdin")
          refusals(trunk, 1)
          gateway = mesh_address(beta, "gateway", "${gatewayId}")
          voice = mesh_address(alpha, "voice", "${voiceId}")
          outbound = f"nsenter --net=/run/idr-mesh-netns/voice/namespace ${sipp} [{gateway}]:5060 -key domain limited.test -i {voice} -m 1 -timeout 10 -timeout_error -nostdin"
          alpha.succeed(f"{outbound} -sf ${refused appCalls "503"} -s +4930555 -p 5091")
          refusals(trunk, 2)
          # Numbers that it does not allow get 403, in To too, but an
          # emergency number goes through, beyond its limit too.
          alpha.succeed(f"{outbound} -sf ${refused appCalls "403"} -s +4930556 -p 5092")
          alpha.succeed(f"{outbound} -sf ${refused otherTo "403"} -s +4930555 -key to +4930556 -p 5098")
          beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'calls +4930555 with +4930556 in To'", timeout=10)
          # UDP may deliver the callee's 180 after its 200 during the pause.
          # SIPp must still establish the call, send BYE and receive its 200.
          alpha.succeed(f"{outbound} -sf ${appUac} -s 112 -p 5093 -d 1000 -pause_msg_ign")
          alpha.succeed("journalctl -u carrier1 | grep -q 'carrier: 112 from provider@edge.carrier.example'")
          # A phone at an address that the gateway ignores reaches nobody but
          # an emergency number, and its call goes on.
          alpha.succeed("ip address add 192.168.1.11/24 dev eth1 && ip address add 192.168.1.12/24 dev eth1")
          beta.succeed("${kamcmd} htable.seti ban s:192.168.1.11 1")
          phone = "${sipp} 192.168.1.2:5060 -m 1"

          # A phone's call that gets no answer, and reaches neither
          # instance of the application.
          def unanswered(address, domain, scenario, number, port):
              log = f"/tmp/unanswered-{port}.log"
              alpha.fail(f"{phone} -i {address} -key domain {domain} -sf {scenario} -s {number} -p {port} -timeout 3 -timeout_error -nostdin -trace_msg -message_file {log}")
              alpha.succeed(f"grep -q 'message sent' {log}")
              alpha.fail(f"grep -q 'message received' {log}")
              for machine in [alpha, beta]:
                  assert count(machine, "voice", f"provider@{address}:{port}") == 0, machine.name

          # A different group on the same listener admits this address.
          unanswered("192.168.1.12", "closed.test", "${phoneUac}", "1001", 5102)
          unanswered("192.168.1.11", "phones.test", "${phoneUac}", "1001", 5094)
          before = calls()
          run("emergency-call", f"{phone} -i 192.168.1.11 -key domain phones.test -sf ${phoneUac} -s 112 -p 5095 -d 10000")
          retry(lambda _: calls() > before, timeout_seconds=30)
          # That call is its group's one: another phone's call gets 503.
          alpha.succeed(f"{phone} -i 192.168.1.12 -key domain phones.test -sf ${refused phoneCalls "503"} -s 1001 -p 5096 -timeout 10 -timeout_error -nostdin")
          refusals("refusing a call of c-${voiceId}-phones, which takes 1 at most", 1)
          # Once a phone at the address fails to authenticate, here as an
          # unknown user of the staff's group, the address starts no
          # emergency call, but the one that it has goes on to its BYE.
          unanswered("192.168.1.11", "staff.test", "${forgedUac}", "112", 5101)
          assert "value: 2" in beta.succeed("${kamcmd} htable.get ban s:192.168.1.11")
          unanswered("192.168.1.11", "phones.test", "${phoneUac}", "112", 5099)
          succeeded("emergency-call")
          succeeded("limited")
          # In a call through the trunk, the application transfers to no
          # number that the trunk does not allow.
          alpha.succeed(f"{outbound} -sf ${appRefer} -s +4930555 -key refer +4930556 -p 5100 -d 1000")
          beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'transfers a call to sip:+4930556@limited.test, which t-${voiceId}-limited does not allow'", timeout=10)

    '';
    callDrain = ''
      with subtest("a draining application finishes its dialog while new calls reach the other replica"):
          invocation = "systemctl show voice.service -p InvocationID --value"
          original = alpha.succeed(invocation).strip()
          command("/dial sip:+4930558@carrier.test;transport=tls")
          alpha.wait_until_succeeds("journalctl -u callee | grep -q 'Call established'", timeout=30)
          retry(lambda _: established(alpha) == 1, timeout_seconds=30)

          old_address = ipaddress.ip_address(mesh_address(alpha, "voice", "${voiceId}"))
          other_address = ipaddress.ip_address(mesh_address(beta, "voice", "${voiceId}"))

          def withdrawn(_):
              peers = json.loads(beta.succeed(inside("cat /run/idr-mesh/peers/${voiceId}.json", "gateway")))
              ready = [ipaddress.ip_address(entry["address"]) for entry in peers["instances"]]
              draining = [ipaddress.ip_address(entry["address"]) for entry in peers["members"]
                          if entry["state"] == "draining" and entry["checks"].get("sip") == "pass"]
              return ready == [other_address] and draining == [old_address]

          alpha.wait_for_unit("idr-mesh-drain@voice.service")
          alpha.succeed("systemctl restart --no-block voice.service")
          retry(withdrawn, timeout_seconds=60)
          beta.wait_until_succeeds("test $(${kamcmd} dispatcher.list | grep -c 'URI:') -eq 1", timeout=30)
          call(1)
          accepted = [established(machine) for machine in (alpha, beta)]
          assert accepted == [1, 1], accepted

          # A re-INVITE from the withdrawn address and a BYE back to it.
          command("/hold")
          alpha.wait_until_succeeds("journalctl -u carrier1 | grep -q 'carrier: in-dialog INVITE with CSeq'", timeout=30)
          held = cseqs("carrier1", "carrier: in-dialog INVITE")[-1]
          alpha.wait_until_succeeds(f"journalctl -u carrier1 | grep -q 'carrier: ACK with CSeq {held}$'", timeout=30)
          ended = count(alpha, "voice", "terminated")
          alpha.succeed("echo '/hangup' | nc -u -w1 127.0.0.1 5601")
          alpha.wait_until_succeeds(f"test $(journalctl -u voice | grep -c terminated) -gt {ended}", timeout=30)
          assert alpha.succeed(invocation).strip() == original

          retry(lambda _: alpha.succeed(invocation).strip() not in ("", original), timeout_seconds=90)
          beta.wait_until_succeeds(healthy(2), timeout=90)
    '';
    replacement = ''
      with subtest("calls that outlive a Kamailio replacement end when a party is gone, or when no side sends media"):
          # A caller that answers pings, at the instance that the gateway gives
          # a call to with none, and one without media, at the other.
          run("pinged", "${sipp} -sf ${./provider-uac.xml} 192.168.1.1:5082 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5072 -mi 192.168.1.1 -mp 6200 -rtp_echo -aa -m 1 -d 300000 -cid_str pinged-call", 400)
          retry(lambda _: calls() == 1, timeout_seconds=30)
          first = alpha if established(alpha) == 1 else beta
          other = beta if first == alpha else alpha
          # A call of the first instance's application, which the carrier
          # challenges inside the dialog only, on hold across the
          # replacement.
          answered = count(alpha, "callee", "Call established")
          command("/dial sip:+4930558@carrier.test;transport=tls", first)
          alpha.wait_until_succeeds(f"test $(journalctl -u callee | grep -c 'Call established') -gt {answered}", timeout=30)
          command("/hold", first)
          alpha.wait_until_succeeds("journalctl -u carrier1 | grep -q 'carrier: in-dialog INVITE with CSeq'", timeout=30)
          first.succeed("systemctl stop voice-health.service")
          beta.wait_until_succeeds(healthy(1), timeout=60)
          before = established(other)
          run("silent", "${sipp} -sf ${./provider-uac.xml} 192.168.1.1:5082 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5074 -mi 192.168.1.1 -mp 6100 -aa -m 1 -d 300000 -cid_str silent-call", 400)
          other.wait_until_succeeds(f"test $(journalctl -u voice | grep -c 'Call established') -gt {before}", timeout=30)
          first.succeed("systemctl start voice-health.service")
          # A phone's call over TCP, whose connection the old generation
          # keeps, and which ends through it after the replacement.
          alpha.succeed("ip address add 192.168.1.12/24 dev eth1")
          before = calls()
          run("phone-tcp", "${sipp} 192.168.1.2:5060 -key domain phones.test -i 192.168.1.12 -t t1 -m 1 -sf ${phoneUac} -s 1001 -p 5097 -d 45000", 120)
          retry(lambda _: calls() > before, timeout_seconds=30)
          # A deployment replaces Kamailio: the new generation takes the calls
          # over at once, while the old one drains.
          generations = "/run/idr-sip-gateway/generations.json"
          slot = beta.succeed(f"jq -r '.content[0].slot' {generations}").strip()
          beta.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test", timeout=180)
          beta.wait_until_succeeds(f"jq -e 'any(.content[]; .state == \"current\" and .slot != {slot})' {generations}", timeout=60)
          # Once it has loaded the old one's dialogs, it counts the
          # application's four calls, and refuses a fifth.
          def counted(profile, value):
              return int(beta.succeed(f"${kamcmd} dlg.profile_get_size {profile} s:{value}").strip())
          retry(lambda _: counted("app", "${voiceId}") == 4, timeout_seconds=30)
          assert counted("party", "c-${voiceId}-phones") == 1
          alpha.succeed("${sipp} -sf ${refused callerCalls "503"} 192.168.1.2:5060 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5078 -m 1 -timeout 10 -timeout_error -nostdin")
          refusals("refusing a call of application ${voiceId}, which takes 4 at most", 1)
          # The phone's call ends through the old generation, and the new one
          # counts it no longer, before any ping.
          succeeded("phone-tcp")
          beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'ended through another generation here'", timeout=10)
          retry(lambda _: counted("party", "c-${voiceId}-phones") == 0, timeout_seconds=10)
          assert counted("app", "${voiceId}") == 3
          # The first call's caller goes away; the other's application stops
          # sending media.
          ended = {machine: count(machine, "voice", "terminated") for machine in [first, other]}
          alpha.succeed("systemctl kill --signal=KILL pinged")
          other.succeed(
              "nsenter --net=/run/idr-mesh-netns/voice/namespace nft -f - <<'EOF'\n"
              "table inet quiet { chain output { type filter hook output priority 0; policy accept; udp sport 40000-40999 drop; }; }\n"
              "EOF"
          )
          beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'the call pinged-call gets no answer to its pings; it ends'", timeout=150)
          beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'the call silent-call has had no media for a minute; it ends'", timeout=150)
          beta.fail("journalctl -t kamailio | grep -q 'the call silent-call gets no answer to its pings'")
          # Both ends of each call get a BYE: the applications, and the
          # caller that is still there.
          for machine in [first, other]:
              machine.wait_until_succeeds(f"test $(journalctl -u voice | grep -c terminated) -gt {ended[machine]}", timeout=30)
          alpha.wait_until_fails("systemctl is-active silent", timeout=30)
          # The held call's requests through the new generation have the
          # CSeq that the challenge before the replacement raised too: each
          # one that the carrier gets is one higher than the one before.
          held = cseqs("carrier1", "carrier: in-dialog INVITE")[-1]
          command("/resume", first)
          # The carrier answers the resumed call's INVITE after its
          # challenge, and gets its ACK.
          alpha.wait_until_succeeds(f"journalctl -u carrier1 | grep -q 'carrier: ACK with CSeq {held + 2}$'", timeout=30)
          alpha.succeed(f"journalctl -u carrier1 | grep -q 'carrier: ACK with CSeq {held}$'")
          ended = count(alpha, "callee", "terminated")
          command("/hangup", first)
          alpha.wait_until_succeeds(f"test $(journalctl -u callee | grep -c terminated) -gt {ended}", timeout=30)
          found = sorted({int(n) for n in alpha.succeed("journalctl -u carrier1 | grep -o 'carrier: in-dialog .* with CSeq [0-9]*' | awk '{print $NF}'").split()})
          assert found == list(range(found[0], found[0] + 5)), found

      with subtest("a new Kamailio skips the carrier's server that the checks of the one it replaces found down"):
          down = int(beta.succeed(checked("does not answer")).strip())
          alpha.succeed("systemctl stop carrier1.service")
          beta.wait_until_succeeds(checked_more("does not answer", down), timeout=60)
          slot = beta.succeed(f"jq -r '.content[] | select(.state == \"current\") | .slot' {generations}").strip()
          beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
          beta.wait_until_succeeds(f"jq -e 'any(.content[]; .state == \"current\" and .slot != {slot})' {generations}", timeout=60)
          # The new one's status has it down at once: its own checks would
          # take two timeouts of 8 seconds.
          switched = beta.succeed("date +%s").strip()
          beta.wait_until_succeeds(f"test $(stat -c %Y /run/idr-sip-gateway/status.json) -gt {switched}", timeout=30)
          beta.succeed("jq -e '(.trunks[] | select(.trunk == \"carrier\") | .servers) == [{uri: \"sip:192.168.1.1:5080\", up: false}, {uri: \"sip:192.168.1.1:5082\", up: true}]' /run/idr-sip-gateway/status.json")
          servers, took = call_out_through("handover", "carrier2")
          assert servers == ["5082"], servers
          assert took < 8, took
    '';
    supervision = ''
      generations = "/run/idr-sip-gateway/generations.json"

      with subtest("a supervisor that takes over from one of another version finds the running Kamailio again"):
          found = "found again from what runs"
          assert count(beta, "gateway", found) == 0
          old = json.loads(beta.succeed(f"cat {generations}"))["content"][0]
          # A request of a supervisor at another path, which the running one
          # gives way to. That one leaves the state as another version would
          # have, before it starts the supervisor itself.
          supervisor = beta.succeed("systemctl cat gateway.service | grep -o '/nix/store/[^ ]*-idr-sip-supervisor/bin/idr-sip-supervisor' | head -n 1").strip()
          beta.succeed(
              "printf '%s\\n' '#!/run/current-system/sw/bin/sh'"
              + f" \"/run/current-system/sw/bin/sed -i 's/\\\"version\\\":1/\\\"version\\\":2/' {generations}\""
              + f" 'exec {supervisor} \"$@\"' > /run/other-supervisor && chmod 0755 /run/other-supervisor"
          )
          # As the gateway's user writes it, whose later requests replace it.
          beta.succeed("printf '%s' '{\"version\":1,\"configuration\":\"\",\"supervisor\":\"/run/other-supervisor\"}' > /run/requested && chown $(stat -c %u:%g /run/idr-sip-gateway/) /run/requested && mv /run/requested /run/idr-sip-gateway/requested")
          beta.wait_until_succeeds(f"test $(journalctl -u gateway | grep -c '{found}') -gt 0", timeout=30)
          # The deployment's own request ends the hand-overs; a generation
          # with the configuration replaces the one that was found, which
          # drains.
          beta.succeed("systemctl reload gateway.service")
          beta.wait_until_succeeds(f"jq -e 'any(.content[]; .state == \"current\" and .slot != {old['slot']})' {generations}", timeout=90)
          beta.succeed(f"jq -e 'any(.content[]; .state == \"draining\" and .pid == {old['pid']})' {generations}")
          beta.succeed(f"kill -0 {old['pid']}")
          beta.succeed("systemctl is-active gateway.service")

      with subtest("a Kamailio that does not stop is ended, and the oldest records go when the filesystem is too full"):
          # A complete record, older than its kind's wait for an upload, which
          # takes more of the gateway's small filesystem than the limit of the
          # deployment below allows.
          beta.succeed("install -d /var/lib/idr-sip-gateway/cdrs && dd if=/dev/zero of=/var/lib/idr-sip-gateway/cdrs/old.jsonl bs=1M count=1 status=none && touch -d '1 day ago' /var/lib/idr-sip-gateway/cdrs/old.jsonl && chown -R $(stat -c %u:%g /var/lib/idr-sip-gateway/) /var/lib/idr-sip-gateway/cdrs")
          # It hears no signal but the last one.
          beta.succeed(f"kill -STOP {old['pid']}")
          beta.succeed("/run/booted-system/specialisation/limited/bin/switch-to-configuration test", timeout=180)
          beta.wait_until_succeeds("test $(journalctl -u gateway | grep -c 'did not stop and is ended') -gt 0", timeout=120)
          beta.wait_until_succeeds(f"jq -e '.content | length == 1' {generations}", timeout=30)
          beta.fail(f"kill -0 {old['pid']}")
          beta.wait_until_fails("test -e /var/lib/idr-sip-gateway/cdrs/old.jsonl", timeout=60)
          beta.wait_until_succeeds("grep -q '^idr_sip_records_deleted_total{gateway=\"gateway\"} [1-9]' /run/idr-sip-gateway/metrics.prom", timeout=30)
          beta.succeed("systemctl is-active gateway.service")
    '';
    trunksCheck = name: subtests: voiceConfig:
      pkgs.testers.runNixOSTest ({meshFixture, ...}: {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        inherit name;

        defaults = {
          environment.systemPackages = [pkgsLinux.sipp pkgsLinux.tcpdump pkgsLinux.netcat-openbsd pkgsLinux.iproute2];
          networking.firewall.filterForward = true;
          system.services.voice.imports = [(voice meshFixture) voiceConfig];
        };

        nodes = {
          # The carrier, its DNS, callers and a callee.
          alpha = {
            networking.firewall.trustedInterfaces = ["eth1"];
            services.dnsmasq = {
              enable = true;
              resolveLocalQueries = false;
              settings = {
                listen-address = "192.168.1.1";
                bind-dynamic = true;
                no-resolv = true;
                srv-host = [
                  "_sip._udp.edge.carrier.example,sip1.carrier.test,5080,10,10"
                  "_sip._udp.edge.carrier.example,sip2.carrier.test,5082,20,10"
                ];
                host-record = ["sip1.carrier.test,192.168.1.1" "sip2.carrier.test,192.168.1.1"];
              };
            };
            systemd.services =
              lib.mapAttrs (name: port: {
                serviceConfig = {
                  ExecStart = "${lib.getExe' pkgsLinux.kamailio "kamailio"} -DD -E -f ${carrier} -l udp:192.168.1.1:${toString port} -Y /run/${name}";
                  RuntimeDirectory = name;
                };
              }) {
                carrier1 = 5080;
                carrier2 = 5082;
              }
              // {
                callee.serviceConfig = {
                  ExecStart = "${lib.getExe pkgsLinux.baresip} -f ${callee}";
                  WorkingDirectory = "/tmp";
                };
              };
          };
          # The gateway, which finds the carrier by DNS.
          beta = {nodes, ...}: {
            idr.network.dns.nameservers = ["192.168.1.1"];
            # The gateway's state on a small filesystem of its own, of which one
            # record is a share that counts.
            virtualisation.fileSystems."/var/lib/private/idr-sip-gateway" = {
              device = "tmpfs";
              fsType = "tmpfs";
              options = ["size=32m" "mode=0700"];
            };
            system.services.gateway = {
              imports = [
                top.self.modules.service.sip-gateway
                nodes.alpha.system.services.voice.idr.sip.gateways.main.module
              ];
              idr.mesh.id = gatewayId;
              idr.sip.gateway.emergencyNumbers = ["112"];
              # Checks of the carrier's servers that find one down in seconds.
              idr.sip.gateway.trunkChecks.interval = 3;
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            # A changed setting of Kamailio, which a new generation takes.
            specialisation.changed.configuration.system.services.gateway.idr.sip.gateway.protection.banTime = 7200;
            # A generation that drains stops after 20 seconds, and nearly all of
            # the filesystem is to stay free.
            specialisation.limited.configuration.system.services.gateway.idr.sip.gateway = {
              drainLimit = 20;
              keepFree = 99;
            };
          };
        };

        testScript =
          ''
            ${meshFixture.script}
            import ipaddress
            import json
            import re
            import time
            # The gateway's own metrics, which it writes every 5 seconds.
            metrics = "/run/idr-sip-gateway/metrics.prom"

            def healthy(instances):
                return f"grep -q '^idr_sip_instances_healthy{{gateway=\"gateway\",application=\"${voiceId}\"}} {instances}' {metrics}"

            def command(line, machine=alpha):
                return machine.succeed(inside(f"sh -c \"echo '{line}' | nc -u -w1 127.0.0.1 5600\"", "voice"))

            def count(machine, unit, text):
                return int(machine.succeed(f"journalctl -u {unit} | grep -c '{text}' || true").strip())

            def established(machine):
                return count(machine, "voice", "Call established")

            # The application's call through the carrier to its callee, which
            # the callee answers and the application ends. Returns the seconds
            # until the server took it.
            def call_out(server, number="+4930555"):
                started = time.monotonic()
                before = established(alpha)
                answered = count(alpha, "callee", "Call established")
                ended = count(alpha, "callee", "terminated")
                taken = f"carrier: {number} from +4930999@customer.example"
                reached = count(alpha, server, taken)
                command(f"/dial sip:{number}@carrier.test;transport=tls")
                alpha.wait_until_succeeds(f"test $(journalctl -u {server} | grep -c '{taken}') -gt {reached}", timeout=30)
                took = time.monotonic() - started
                alpha.wait_until_succeeds(f"test $(journalctl -u voice | grep -c 'Call established') -gt {before}", timeout=30)
                alpha.wait_until_succeeds(f"test $(journalctl -u callee | grep -c 'Call established') -gt {answered}", timeout=30)
                alpha.succeed("nsenter --net=/run/idr-mesh-netns/voice/namespace ss -tn state established '( dport = :5061 )' | grep -q :5061")
                alpha.sleep(2)
                command("/hangup")
                alpha.wait_until_succeeds(f"test $(journalctl -u callee | grep -c terminated) -gt {ended}", timeout=30)
                return took

            # The gateway's lines about the checks of the carrier's first server
            # that say `text`, and a condition that there are more than `before`.
            def checked(text):
                return f"journalctl -t kamailio | grep -c 'the trunk server sip:192.168.1.1:5080 for edge.carrier.example {text}' || true"

            def checked_more(text, before=0):
                return f"test $({checked(text)}) -gt {before}"

            # RTP packets of a capture, also SRTP, whose headers are plain.
            def packets(machine, pcap, expression):
                return int(machine.succeed(f"tcpdump -T rtp -r {pcap} -n '{expression}' 2>/dev/null | grep -c udp/rtp || true").strip())

            def capture(machine, name, run):
                machine.succeed(f"systemd-run --unit=capture-{name} {run} -w /tmp/{name}.pcap udp")
                machine.sleep(1)

            # The application's call through the carrier, captured: the ports of
            # the carrier's servers that the gateway sent its INVITEs to, in order,
            # each once for its retransmissions and challenges, and the seconds
            # until `server` took it.
            def call_out_through(name, server, number="+4930555"):
                capture(alpha, name, "/run/current-system/sw/bin/tcpdump -i eth1")
                took = call_out(server, number)
                alpha.succeed(f"systemctl stop capture-{name}")
                invites = alpha.succeed(f"tcpdump -r /tmp/{name}.pcap -n 'dst host 192.168.1.1 and udp[8:4] = 0x494e5649' 2>/dev/null")
                ports = re.findall(r"> 192\.168\.1\.1\.(\d+):", invites)
                return [port for i, port in enumerate(ports) if i == 0 or ports[i - 1] != port], took

            # The carrier's caller, which the callee's media comes back to.
            def call(seconds):
                run("callers", f"${sipp} -sf ${./provider-uac.xml} 192.168.1.1:5080 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5070 -mi 192.168.1.1 -rtp_echo -m 1 -d {seconds * 1000}")
                succeeded("callers")

            def run(unit, command, seconds=60):
                alpha.succeed(f"systemd-run --unit={unit} {command} -timeout {seconds} -timeout_error -trace_err -nostdin")

            def succeeded(unit):
                alpha.wait_until_fails(f"systemctl is-active {unit}", timeout=90)
                assert alpha.succeed(f"systemctl show {unit} --property=Result --value").strip() == "success", unit

            # A workload's address in a service's /96 of the mesh.
            def mesh_address(machine, service, id):
                interfaces = json.loads(machine.succeed(f"nsenter --net=/run/idr-mesh-netns/{service}/namespace ip -j -6 address show scope global"))
                network = ipaddress.ip_network(f"{mesh_prefix}:{id[0:4]}:{id[4:8]}:{id[8:12]}::/96")
                return next(a["local"] for i in interfaces for a in i["addr_info"] if ipaddress.ip_address(a["local"]) in network)

            def calls():
                return established(alpha) + established(beta)

            # The gateway's refusals of calls beyond a limit, as it logs them.
            # The CSeqs of a carrier's server's log lines.
            def cseqs(server, text):
                return [int(n) for n in alpha.succeed(f"journalctl -u {server} | grep -o '{text} with CSeq [0-9]*' | awk '{{print $NF}}'").split()]

            def refusals(text, times):
                beta.wait_until_succeeds(f"test $(journalctl -t kamailio | grep -c '{text}') -eq {times}", timeout=10)

            setup_mesh()
            alpha.succeed("systemctl start carrier1.service carrier2.service callee.service")
            for machine in [alpha, beta]:
                machine.succeed("systemctl start voice.service")
            beta.succeed("systemctl start gateway.service")
            for machine in [alpha, beta]:
                wait_registered(machine, "voice")
            wait_registered(beta, "gateway")
            beta.wait_until_succeeds(healthy(2), timeout=90)

          ''
          + subtests;
      });
  in {
    checks.sip-trunks = trunksCheck "sip-trunks" main {};
    checks.sip-call-drain = trunksCheck "sip-call-drain" callDrain {
      idr.mesh.rolling = {
        enable = true;
        drainSeconds = 60;
      };
    };
    checks.sip-replacement = trunksCheck "sip-replacement" replacement {};
    checks.sip-supervision = trunksCheck "sip-supervision" supervision {};
  };
}
