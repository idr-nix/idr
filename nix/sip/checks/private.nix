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
    app = import ./baresip.nix {pkgs = pkgsLinux;} {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes";
      control = 5600;
    };
  in {
    checks.sip-private = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "sip-private";
      nodes.alpha.environment.systemPackages = [pkgsLinux.sipp];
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
              gateway.idr.mesh.publish
              == []
              && !gateway.idr.mesh.internet.enable
              && gateway.idr.sip.gateway.ipsecRules
              == {
                inbound = [sip media];
                outbound = [sip];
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
