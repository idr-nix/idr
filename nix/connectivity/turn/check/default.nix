# idr-turn against idr's coturn: discovery on a shared socket, and relaying
# between private IPv6 and IPv4 addresses in each mode.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    haskellPackages = pkgsLinux.callPackage ../../../haskell/package-set.nix {};
    coturn = top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.coturn;
    client = pkgsLinux.runCommand "idr-turn-check-client" {
      nativeBuildInputs = [(haskellPackages.ghcWithPackages (p: [p.async p.bytestring p.containers p.network p.stm (haskellPackages.callPackage ../. {})]))];
    } "mkdir -p $out/bin; ghc -Wall -Werror -threaded -XGHC2021 -XLambdaCase -XOverloadedStrings -outputdir . -o $out/bin/turn-client ${./Main.hs}";
  in {
    checks.connectivity-turn = pkgs.testers.runNixOSTest {
      name = "connectivity-turn";

      nodes = {
        client = {
          networking.firewall.enable = false;
          environment.systemPackages = [client pkgsLinux.iproute2 pkgsLinux.openssl];
        };
        server = {
          networking.firewall.enable = false;
          # The relay addresses are private.
          networking.interfaces.lo.ipv6.addresses = [
            {
              address = "fd7e::1";
              prefixLength = 128;
            }
          ];
          environment.systemPackages = [pkgsLinux.nftables pkgsLinux.openssl];
          systemd.services.coturn = {
            serviceConfig = {
              ExecStart = "${lib.getExe' coturn "turnserver"} -c /run/turn/turnserver.conf";
              Restart = "always";
            };
          };
        };
      };

      testScript = ''
        import re
        import shlex

        start_all()
        for machine in machines:
            machine.wait_for_unit("multi-user.target")
        SERVER4 = "192.168.1.2"
        SERVER6 = "2001:db8:1::2"

        server.succeed(
            "mkdir -p /run/turn /tmp/shared/turn",
            "cd /run/turn && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out ca.pem -subj /CN=authority -days 3650",
            "cd /run/turn && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout key.pem -out cert.pem -subj /CN=server -addext subjectAltName=DNS:turn.test -addext basicConstraints=critical,CA:FALSE -CA ca.pem -CAkey ca.key -days 3650",
            "openssl rand -hex 32 > /run/turn/secret",
            "cp /run/turn/ca.pem /run/turn/secret /tmp/shared/turn",
        )
        # Nonces expire within seconds, and a user has three allocations, so
        # that those that a client leaves behind show.
        configuration = f"""
        listening-ip={SERVER4}
        listening-ip={SERVER6}
        relay-ip=fd7e::1
        stun-backward-compatibility
        realm=turn.test
        cert=/run/turn/cert.pem
        pkey=/run/turn/key.pem
        dtls
        use-auth-secret
        static-auth-secret={server.succeed("cat /run/turn/secret").strip()}
        allowed-peer-ip=fd7e::1
        denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
        no-tcp-relay
        stale-nonce=5
        user-quota=3
        verbose
        log-file=stdout
        simple-log
        pidfile=/run/turn/pid
        """
        server.succeed(f"printf %s {shlex.quote(configuration)} > /run/turn/turnserver.conf", "systemctl start coturn")
        for port in [3478, 5349]:
            server.wait_for_open_port(port, SERVER4)
        client.succeed("cp -r /tmp/shared/turn /run/turn")

        def credentials(name, lifetime=3600):
            """The user name, and the file on the client with its password."""
            user = f"{int(client.succeed('date +%s')) + lifetime}:{name}"
            client.succeed(f"printf %s {user} | openssl dgst -sha1 -hmac $(cat /run/turn/secret) -binary | base64 > /run/turn/{name}")
            return f"{user} /run/turn/{name}"

        def run(command, mode, who, address=SERVER6, domain="turn.test", authority="/run/turn/ca.pem"):
            return client.succeed(f"timeout 60 turn-client {command} {domain} {authority} {address} {mode} {who}")

        def fragments():
            return client.succeed("nstat -asz IpFragCreates Ip6FragCreates | awk '/Frag/ {total += $2} END {print total}'").strip()

        with subtest("a shared socket accepts both mapped address attributes over UDP and DTLS"):
            for address, own in [(SERVER4, "192.168.1.1"), (SERVER6, "[2001:db8:1::1]")]:
                output = client.succeed(f"timeout 60 turn-client discover turn.test /run/turn/ca.pem {address}")
                assert output.count(f"mapped {own}:") == 4, output
            client.fail(f"turn-client discover other.test /run/turn/ca.pem {SERVER6}")

        with subtest("one allocation relays to several peers in every mode, without fragments, and leaves nothing behind"):
            who = credentials("relay")
            for mode in ["udp", "dtls", "tls"]:
                for address in [SERVER6, SERVER4]:
                    # The server frees a deleted allocation within seconds.
                    client.wait_until_succeeds(f"timeout 60 turn-client relay turn.test /run/turn/ca.pem {address} {mode} {who} | grep -Fx done", timeout=20)
            assert fragments() == "0", fragments()

        with subtest("failures reach the caller by their kind"):
            good = credentials("good")
            assert "relay [fd7e::1]:" in run("relay", "udp", good)
            client.succeed("echo wrong > /run/turn/wrong")
            wrong = f"{good.split()[0]} /run/turn/wrong"
            expired = credentials("expired", -60)
            for mode in ["udp", "dtls", "tls"]:
                assert "failed: Unauthorized" in run("relay", mode, wrong)
                assert "failed: Unauthorized" in run("relay", mode, expired)
                assert "failed: Refused 403" in run("forbidden", mode, credentials(f"forbidden-{mode}"))
                assert "failed: Refused 486" in run("quota", mode, credentials(f"quota-{mode}"))
            for mode in ["dtls", "tls"]:
                assert "failed: Untrusted" in run("relay", mode, good, domain="other.test")
                assert "failed: Untrusted" in run("relay", mode, good, authority="system")
            assert "failed: Unexpected" in run("relay", "udp", good, domain="other.test")

        def arrived(mode):
            return len(re.findall("^got ", client.succeed(f"journalctl -u hold-{mode} -o cat"), re.MULTILINE))

        with subtest("allocations outlive their nonces and an outage, and a restart of the server ends them"):
            modes = ["udp", "dtls", "tls"]
            for mode in modes:
                client.succeed(f"systemd-run --unit hold-{mode} turn-client hold turn.test /run/turn/ca.pem {SERVER6} {mode} {credentials(f'hold-{mode}')}")
            for mode in modes:
                client.wait_until_succeeds(f"journalctl -u hold-{mode} -o cat | grep -q '^got '", timeout=30)
            client.succeed("sleep 25")
            assert "error 438" in server.succeed("journalctl -u coturn -o cat")
            client.succeed("ip link set eth1 down", "sleep 12", "ip link set eth1 up")
            client.succeed("ip -6 address replace 2001:db8:1::1/64 dev eth1 nodad")
            before = {mode: arrived(mode) for mode in modes}
            client.succeed("sleep 25")
            for mode in modes:
                assert arrived(mode) > before[mode] + 20, (mode, before[mode], arrived(mode))
            ipv4 = configuration.replace("fd7e::1", SERVER4)
            server.succeed(f"printf %s {shlex.quote(ipv4)} > /run/turn/turnserver.conf", "systemctl restart coturn")
            for mode in modes:
                client.wait_until_succeeds(f"journalctl -u hold-{mode} -o cat | grep '^failed: '", timeout=60)
            server.wait_for_open_port(5349, SERVER4)

        with subtest("an IPv4-only relay carries data even when the client connects over IPv6"):
            for mode in modes:
                output = run("relay", mode, credentials(f"ipv4-{mode}"))
                assert f"relay {SERVER4}:" in output and "done" in output, output
            assert fragments() == "0", fragments()

        with subtest("TLS works where UDP is blocked"):
            # Dropped on arrival, as by a network on the way: the client is not told.
            server.succeed("nft add table inet block", "nft 'add chain inet block input { type filter hook input priority 0; }'", "nft add rule inet block input udp dport { 3478, 5349 } drop")
            who = credentials("blocked")
            for mode in ["udp", "dtls"]:
                assert "failed: TimedOut" in run("relay", mode, who)
            assert "done" in run("relay", "tls", who)

        with subtest("no log names a secret"):
            status, output = client.execute("cd /run/turn && journalctl -o cat | grep -F -f secret -f hold-udp -f hold-dtls -f hold-tls")
            assert status == 1, output
      '';
    };
  };
}
