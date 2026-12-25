_: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    # Two home networks side by side, so that waiting for a PCP lease to
    # expire and for a changed UPnP address overlap. Each gateway is the
    # other network's outside world.
    checks.connectivity-portmap = pkgs.testers.runNixOSTest (let
      internal = 41000;
      address = value:
        lib.mkForce [
          {
            address = value;
            prefixLength = 24;
          }
        ];
      gateway = lan: public: {
        virtualisation.vlans = [1 lan];
        networking = {
          useDHCP = false;
          nftables.enable = true;
          nat = {
            enable = true;
            internalInterfaces = ["eth2"];
            externalInterface = "eth1";
          };
          firewall.trustedInterfaces = ["eth2"];
          interfaces.eth1.ipv4.addresses = address public;
          interfaces.eth2.ipv4.addresses = address "192.168.${toString lan}.1";
        };
        services.miniupnpd = {
          enable = true;
          externalInterface = "eth1";
          internalIPs = ["eth2"];
        };
      };
      client = lan: {pkgs, ...}: let
        firewall = import ./firewall.nix;
      in {
        virtualisation.vlans = [lan];
        networking = {
          useDHCP = false;
          interfaces.eth1.ipv4.addresses = address "192.168.${toString lan}.2";
          defaultGateway = {
            address = "192.168.${toString lan}.1";
            interface = "eth1";
          };
          # A lookup would leave the local network.
          nameservers = ["80.100.100.53"];
          nftables = {
            enable = true;
            tables.nixos-fw.content = firewall.declarations;
            tables.egress = {
              family = "inet";
              content = ''
                counter outside {}
                chain output {
                  type filter hook output priority filter;
                  oifname "eth1" ip daddr != { 192.168.0.0/16, 224.0.0.0/4 } udp sport != ${toString internal} counter name outside
                  oifname "eth1" ip daddr != { 192.168.0.0/16, 224.0.0.0/4 } meta l4proto != udp counter name outside
                }
              '';
            };
          };
          firewall = {
            allowedUDPPorts = [internal];
            extraInputRules = firewall.inputRules;
          };
        };
        systemd.services.echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = echo;
        };
        systemd.services.portmap = {
          wantedBy = ["multi-user.target"];
          after = ["network.target"];
          serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "idr-connectivity";
            # The program itself has to remove the file.
            RuntimeDirectoryPreserve = true;
            ExecStart = "${lib.getExe (pkgs.callPackage ./. {})} ${toString internal} /run/idr-connectivity/mapping.json";
          };
        };
      };
      echo = pkgs.writers.writePython3 "echo" {} ''
        import socket

        server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        server.bind(("", ${toString internal}))
        while True:
            data, sender = server.recvfrom(2048)
            server.sendto(data, sender)
      '';
      # Answers UPnP searches with the given location, and any HTTP request
      # with a redirection to the outside.
      impostor = pkgs.writers.writePython3 "impostor" {} ''
        import socket
        import sys
        import threading
        from http.server import BaseHTTPRequestHandler, HTTPServer


        class Redirect(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", "http://80.100.100.1:8000/")
                self.end_headers()


        server = HTTPServer(("192.168.3.1", 8000), Redirect)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        search = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        search.bind(("239.255.255.250", 1900))
        search.setsockopt(
            socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
            socket.inet_aton("239.255.255.250") + socket.inet_aton("192.168.3.1"))
        reply = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        reply.bind(("192.168.3.1", 0))
        while True:
            _, client = search.recvfrom(2048)
            reply.sendto((
                "HTTP/1.1 200 OK\r\n"
                "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n"
                f"LOCATION: {sys.argv[1]}\r\n\r\n").encode(), client)
      '';
    in {
      name = "connectivity-portmap";
      defaults = {pkgs, ...}: {environment.systemPackages = [pkgs.socat];};
      nodes = {
        pcp = {
          imports = [(gateway 2 "80.100.100.1")];
          services.miniupnpd = {
            upnp = false;
            natpmp = true;
            # The shortest lease that miniupnpd grants.
            appendConfig = ''
              min_lifetime=120
              max_lifetime=121
              lease_file=/run/miniupnpd.leases
            '';
          };
        };
        upnp = {
          imports = [(gateway 3 "80.100.100.2")];
          # After the impostor had its turn.
          systemd.services.miniupnpd.wantedBy = lib.mkForce [];
        };
        alpha = client 2;
        beta = client 3;
      };
      testScript = ''
        import json

        MAPPING = "/run/idr-connectivity/mapping.json"

        def mapping(machine, condition="true", timeout=30):
            machine.wait_until_succeeds(f"test -e {MAPPING} && {condition}", timeout=timeout)
            found = json.loads(machine.succeed(f"cat {MAPPING}"))
            assert found.keys() == {"version", "address", "port"} and found["version"] == 1, found
            return found["address"], found["port"]

        def probe(target):
            return f"test \"$(echo ping | socat -t 1 - UDP4:{target[0]}:{target[1]})\" = ping"

        def lease():
            rows = [row.split(":") for row in pcp.succeed("cat /run/miniupnpd.leases").splitlines()]
            [(client, expires)] = [(row[2], int(row[4])) for row in rows if row[0] == "UDP"][-1:]
            return client, expires

        start_all()
        for machine in [alpha, beta]:
            machine.wait_for_unit("portmap.service")
        upnp.wait_for_unit("nftables.service")

        with subtest("an impostor cannot send the machine out of the local network"):
            for number, location in enumerate(["http://80.100.100.1:8000/", "http://router.example:8000/", "http://192.168.3.1:8000/"]):
                upnp.succeed(f"systemd-run --unit=impostor{number} ${impostor} {location}")
                upnp.wait_until_succeeds("ss -Hlun 'sport = :1900' | grep 239.255.255.250")
                beta.succeed("systemctl restart portmap")
                beta.wait_until_succeeds(
                    "journalctl _SYSTEMD_INVOCATION_ID=$(systemctl show -P InvocationID portmap) -o cat | grep -E 'Failed to (connect to|resolve) HTTP host'",
                    timeout=30)
                beta.fail(f"test -e {MAPPING}")
                served = upnp.succeed(f"journalctl -u impostor{number} -o cat")
                assert ("GET / " in served) == (number == 2), served
                upnp.succeed(f"systemctl stop impostor{number}")

        with subtest("PCP maps the port"):
            pcp_target = mapping(alpha)
            assert pcp_target[0] == "80.100.100.1"
            upnp.succeed(probe(pcp_target))
            client, expires = lease()
            assert client == "192.168.2.2"

        with subtest("UPnP maps the port"):
            upnp.succeed("systemctl start miniupnpd")
            beta.succeed("systemctl restart portmap")
            upnp_target = mapping(beta)
            assert upnp_target[0] == "80.100.100.2"
            pcp.succeed(probe(upnp_target))
            upnp.succeed("ip address add 80.100.100.3/24 dev eth1 && ip address delete 80.100.100.2/24 dev eth1 && ip address replace 80.100.100.3/24 dev eth1")

        with subtest("the PCP lease outlives its first term"):
            pcp.wait_until_succeeds(f"test $(date +%s) -gt {expires + 2}", timeout=130)
            assert lease()[1] > expires
            assert mapping(alpha) == pcp_target
            upnp.succeed(probe(pcp_target))

        with subtest("the file follows the UPnP gateway's address"):
            moved = mapping(beta, f"grep -F 80.100.100.3 {MAPPING}", timeout=140)
            assert moved == ("80.100.100.3", upnp_target[1])
            pcp.succeed(probe(moved))

        with subtest("the mapping follows the uplink"):
            alpha.succeed("ip route delete default")
            alpha.wait_until_fails(f"test -e {MAPPING}", timeout=15)
            alpha.succeed("ip route add default via 192.168.2.1")
            assert mapping(alpha) == pcp_target
            alpha.succeed("ip address flush dev eth1 && ip address add 192.168.2.77/24 dev eth1")
            alpha.wait_until_fails(f"test -e {MAPPING}", timeout=15)
            alpha.succeed("ip route add default via 192.168.2.1")
            pcp_target = mapping(alpha)
            assert lease()[0] == "192.168.2.77"
            upnp.succeed(probe(pcp_target))

        with subtest("stopping deletes the file and the mapping"):
            for machine, router, outside, target in [(alpha, pcp, upnp, pcp_target), (beta, upnp, pcp, moved)]:
                rule = f"nft list table inet miniupnpd | grep 'dport {target[1]} '"
                router.succeed(rule)
                machine.succeed("systemctl stop portmap")
                assert machine.succeed("systemctl show -P Result portmap").strip() == "success"
                machine.succeed("test -d /run/idr-connectivity/")
                machine.fail(f"test -e {MAPPING}")
                router.fail(rule)
                outside.fail(probe(target))

        with subtest("nothing but the mapped traffic left the local network"):
            for machine in [alpha, beta]:
                count = "nft list counter inet egress outside | grep 'packets 0 '"
                machine.succeed(count)
                machine.execute("ping -c 1 -W 1 80.100.100.1")
                machine.fail(count)
      '';
    });
  };
}
