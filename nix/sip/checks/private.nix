# The carrier reaches a dual-stack SIP gateway on a private link. Its calls
# carry media to an application on another machine over the IPv6 mesh.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    voiceId = "666666666666";
    gatewayId = "777777777777";
    gateway4 = "10.87.6.2";
    gateway6 = "fd03:87:6::2";
    carrier4 = "10.87.6.1";
    carrier6 = "fd03:87:6::1";
    # Test-only identities of the carrier's TLS server and of the gateway's
    # account at it.
    identities = pkgsLinux.runCommand "sip-private-test-identities" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      mkdir "$out"
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 -subj /CN=carrier-ca -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign -keyout ca.key -out "$out/ca.pem"
      for name in carrier.test account; do
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$name" -keyout "$out/$name.key" -out leaf.csr
        echo "subjectAltName=DNS:$name" > extensions
        openssl x509 -req -in leaf.csr -CA "$out/ca.pem" -CAkey ca.key -CAcreateserial -days 36500 -extfile extensions -out "$out/$name.pem"
      done
    '';
    tlsCarrier = pkgsLinux.writeText "tls-carrier.py" ''
      import socketserver
      import ssl

      context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
      context.load_cert_chain("${identities}/carrier.test.pem", "${identities}/carrier.test.key")
      context.load_verify_locations("${identities}/ca.pem")
      context.verify_mode = ssl.CERT_REQUIRED

      class Connection(socketserver.StreamRequestHandler):
          def handle(self):
              account = dict(self.connection.getpeercert()["subject"][0])["commonName"]
              while line := self.rfile.readline():
                  if not line.strip():
                      continue
                  headers = []
                  size = 0
                  while header := self.rfile.readline().strip():
                      key, value = header.split(b":", 1)
                      if key.lower() == b"content-length":
                          size = int(value)
                      elif key.lower() in (b"via", b"from", b"to", b"call-id", b"cseq"):
                          headers.append(header + (b";tag=carrier" if key.lower() == b"to" else b""))
                  self.rfile.read(size)
                  if line.startswith(b"INVITE "):
                      print(account, line.decode().strip(), flush=True)
                      self.wfile.write(b"\r\n".join([b"SIP/2.0 486 Busy Here", *headers, b"Content-Length: 0", b"", b""]))

      class Carrier(socketserver.ThreadingTCPServer):
          allow_reuse_address = True

      with Carrier(("${carrier4}", 5081), Connection) as server:
          server.socket = context.wrap_socket(server.socket, server_side=True)
          server.serve_forever()
    '';
    app = import ./baresip.nix {pkgs = pkgsLinux;} {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes";
      control = 5600;
    };
  in {
    checks.sip-private = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "sip-private";
      nodes.alpha.environment.systemPackages = [pkgsLinux.sipp pkgsLinux.netcat-openbsd];
      nodes.alpha.system.services.voice = {
        imports = [top.self.modules.service.sip];
        idr.mesh.id = voiceId;
        idr.sip.mediaPorts = {
          from = 40000;
          to = 40999;
        };
        idr.sip.gateways.main = {
          id = gatewayId;
          psk.exec = "printf %s ${meshFixture.psk}";
          trunks.carrier = {
            host = carrier6;
            domain = "carrier.test";
            numbers = ["1001"];
            sources = [carrier4 carrier6];
          };
          trunks.account = {
            host = carrier4;
            domain = "account.test";
            sources = [carrier4 carrier6];
            direction = "outbound";
            port = 5081;
            transport = "tls";
            tlsProfile = "account";
          };
        };
        process.argv = [(lib.getExe pkgsLinux.baresip) "-f" app];
        systemd.service = {
          wantedBy = lib.mkOverride 900 [];
          serviceConfig.DynamicUser = true;
          serviceConfig.WorkingDirectory = "/tmp";
          serviceConfig.ExecStartPre = import ./mesh-address.nix {pkgs = pkgsLinux;};
        };
      };
      nodes.beta = {
        config,
        nodes,
        ...
      }: let
        gateway = config.system.services.gateway;
        media = {
          proto = "udp";
          port = {
            from = 20000;
            to = 29999;
          };
        };
        sip = {
          proto = "udp";
          port = 5060;
        };
      in {
        assertions = [
          {
            assertion =
              gateway.idr.network.links.physical.publish
              == []
              && (gateway.idr.network.links.physical.routes or []) == []
              && gateway.idr.sip.gateway.ipsecRules
              == {
                inbound = [sip media];
                outbound = [
                  {
                    proto = "tcp";
                    port = 5081;
                  }
                  sip
                ];
                outboundLocal = [media];
              };
            message = "A private UDP trunk needs its SIP ports and locally allocated media ports through the site.";
          }
        ];
        environment.systemPackages = [pkgsLinux.sipp pkgsLinux.tcpdump pkgsLinux.iproute2];
        networking.firewall.trustedInterfaces = ["carrier"];
        system.services.gateway = {
          imports = [nodes.alpha.system.services.voice.idr.sip.gateways.main.module];
          idr.mesh.id = gatewayId;
          idr.sip.gateway.tls.clientProfiles.account = {
            server_name = "carrier.test";
            ca_list.path = "${identities}/ca.pem";
            certificate.path = "${identities}/account.pem";
            private_key.exec = "${pkgsLinux.coreutils}/bin/cat ${identities}/account.key";
          };
          idr.sip.gateway.privateAddresses = [gateway4 gateway6];
          systemd.service.wantedBy = lib.mkOverride 900 [];
        };
      };

      testScript = ''
        ${meshFixture.script}
        setup_mesh()
        alpha.succeed("systemctl start voice.service")
        beta.succeed("systemctl start --no-block gateway.service")
        namespace = "/run/idr-mesh-netns/gateway/namespace"
        beta.wait_until_succeeds(f"mountpoint -q {namespace}", timeout=60)
        gateway = f"nsenter --net={namespace} "
        # This fixture supplies the same local socket addresses that an IPsec
        # attachment binds and routes in production.
        beta.succeed(gateway + "ip link add sip-private type veth peer name carrier netns 1")
        for command in ["link set dev carrier up", "addr add ${carrier4}/24 dev carrier", "-6 addr add ${carrier6}/64 dev carrier nodad"]:
            beta.succeed("ip " + command)
        for command in ["link set dev sip-private up", "addr add ${gateway4}/24 dev sip-private", "-6 addr add ${gateway6}/64 dev sip-private nodad"]:
            beta.succeed(gateway + "ip " + command)

        wait_registered(alpha, "voice")
        wait_registered(beta, "gateway")
        beta.wait_until_succeeds("grep -q '^idr_sip_instances_healthy{gateway=\"gateway\",application=\"${voiceId}\"} 1' /run/idr-sip-gateway/metrics.prom", timeout=90)
        with subtest("an outbound trunk presents its client certificate to the private carrier"):
            beta.succeed("systemd-run --unit=tls-carrier ${lib.getExe pkgsLinux.python3} ${tlsCarrier}")
            beta.wait_until_succeeds("ss -ltn | grep -q '${carrier4}:5081'", timeout=10)
            def call_account(number):
                alpha.succeed(inside(f"sh -c \"echo '/dial sip:{number}@account.test' | nc -u -w1 127.0.0.1 5600\"", "voice"))
                beta.wait_until_succeeds(f"journalctl -u tls-carrier | grep -Fq 'account INVITE sip:{number}@'", timeout=20)
                alpha.wait_for_console_text(rf"sip:{number}@account\.test:.*486 Busy Here", timeout=20)
            call_account("1002")
            beta.fail("timeout 3 ${lib.getExe pkgsLinux.openssl} s_client -connect ${gateway4}:5061 </dev/null")
            beta.succeed("test ! -e /var/lib/idr-sip-gateway/certificate.pem")
            # A mismatched rotation must leave the current generation and its
            # loaded SSL contexts serving, including completely new connections.
            generations = "/run/idr-sip-gateway/generations.json"
            serving = beta.succeed(f"cat {generations}")
            key = beta.succeed("for key in /run/idr-sip-gateway/secrets/sip-profile-*; do if cmp -s ${identities}/account.key \"$key\"; then echo \"$key\"; break; fi; done").strip()
            assert key, "the account's key was not staged"
            try:
                beta.succeed(f"cat ${identities}/carrier.test.key > {key}")
                beta.wait_until_succeeds("journalctl -u gateway | grep -Fq 'the renewed TLS credentials are not valid'", timeout=40)
                beta.succeed("systemctl restart tls-carrier")
                beta.wait_until_succeeds("ss -ltn | grep -q '${carrier4}:5081'", timeout=10)
                call_account("1004")
                assert beta.succeed(f"cat {generations}") == serving
            finally:
                beta.succeed(f"cat ${identities}/account.key > {key}")
        for version, caller, server in [(4, "${carrier4}", "${gateway4}"), (6, "${carrier6}", "${gateway6}")]:
            with subtest(f"the private IPv{version} carrier calls the mesh application and echoes its RTP"):
                capture = f"/tmp/call{version}.pcap"
                beta.succeed(f"systemd-run --unit=capture{version} tcpdump -U -n -i carrier -w {capture} udp")
                beta.wait_until_succeeds(f"journalctl -u capture{version} | grep -q 'listening on carrier'")
                destination = f"[{server}]:5060" if version == 6 else server + ":5060"
                beta.succeed(f"sipp -sf ${./provider-uac.xml} {destination} -s 1001 -key to 1001 -i {caller} -p 5070 -mi {caller} -mp 6000 -rtp_echo -m 1 -d 4000 -timeout 30 -timeout_error -nostdin")
                beta.succeed(f"systemctl stop capture{version}")
                signalling = beta.succeed(f"tcpdump -Anr {capture} 'src host {server} and udp src port 5060'")
                assert f"c=IN IP{version} {server}" in signalling, signalling
                uri_host = f"[{server}]" if version == 6 else server
                for header in ["Contact:", "Record-Route:"]:
                    assert any(line.startswith(header) and uri_host in line for line in signalling.splitlines()), signalling
                assert mesh_prefix not in signalling and "192.168.1.2" not in signalling, signalling
                for direction in ["src", "dst"]:
                    count = beta.succeed(f"tcpdump -nr {capture} '{direction} host {server} and udp {direction} portrange 20000-29999' 2>/dev/null | wc -l")
                    assert int(count) > 20, (direction, count)

        with subtest("private listeners respect trunk sources and keep the generation's port closed"):
            beta.succeed("ip addr add 10.87.6.99/24 dev carrier")
            for source, port in [("10.87.6.99", 5060), ("${carrier4}", 64919)]:
                beta.fail(f"sipp -sf ${./provider-uac.xml} ${gateway4}:{port} -s 1001 -key to 1001 -i {source} -p 5070 -m 1 -timeout 2 -timeout_error -nostdin")

        # No public SIP listener, port translation or Internet access is
        # needed on beta. The host's address never appears in an offer.
        alpha.fail("sipp -sf ${./provider-uac.xml} 192.168.1.2:5060 -s 1001 -key to 1001 -m 1 -timeout 2 -timeout_error -nostdin")
      '';
    });
  };
}
