# A connectivity server alone, without etcd or the mesh, and a machine that
# takes its access from the server's configuration: rendezvous over NATS,
# relays between two clients, what neither may reach, and rotations that the
# server applies before its clients, whose sessions go on.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    domain = "connectivity.test";
    tokens = ../../../testing/fixtures/runtime-secrets;
    # Public test fixtures. The derivation keeps the authority's key.
    pki = guest.runCommand "connectivity-test-pki" {nativeBuildInputs = [guest.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out $out/ca.pem -subj /CN=authority -days 3650
      for name in one two; do
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout $out/$name.key -out $name.csr -subj /O=$name/CN=${domain}
        openssl x509 -req -in $name.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 3650 -out $out/$name.pem -extfile <(echo subjectAltName=DNS:${domain})
      done
    '';
    decryption = {
      imports = with top.self.modules.nixos; [secrets sops];
      sops = {
        age.keyFile = "/etc/test-age-key";
        age.sshKeyPaths = [];
        gnupg.sshKeyPaths = [];
        useSystemdActivation = true;
      };
      environment.etc.test-age-key = {
        source = tokens + "/key.txt";
        mode = "0400";
      };
    };
  in {
    checks.connectivity-server = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (config) nodes;
    in {
      name = "connectivity-server";
      globalTimeout = 10 * 60;

      defaults = {
        _module.args.inputs = top.inputs;
        imports = [decryption];
        environment.systemPackages = [top.self.packages.${guest.stdenv.hostPlatform.system}.coturn guest.natscli guest.openssl];
      };

      nodes = {
        client = {
          networking.hosts.${nodes.server.networking.primaryIPAddress} = [domain];
          networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
            {
              # Outside of the server's sources.
              address = "192.168.1.200";
              prefixLength = 24;
            }
          ];
          idr.secrets = let
            inherit (nodes.server.system.services.connectivity.idr.connectivity) clients;
          in {
            beta-nats = clients.beta.endpoint.natsPassword;
            beta-turn = clients.beta.endpoint.turnPassword;
            alpha-nats = clients.alpha.endpoints.nats.password;
          };
        };

        server = {config, ...}: {
          imports = [
            top.self.modules.nixos.connectivity-server
            top.self.modules.nixos.telemetry
            (import ../../../telemetry/checks/collector.nix {inherit top;})
          ];
          virtualisation.memorySize = 2048;
          idr.network.physical.enable = true;
          networking.nftables.enable = true;
          networking.firewall.filterForward = true;
          # The gateway's namespace names one, which nothing asks here.
          idr.network.dns.nameservers = ["192.168.1.254"];
          idr.secrets = {
            api-token = {
              sopsFile = tokens + "/initial.enc.json";
              format = "json";
              key = "api_token";
            };
            alpha-login.template = "alpha-test";
            tablet-login.template = "tablet";
            tls-cert.exec = lib.mkDefault "cat ${pki}/one.pem";
            tls-key.exec = lib.mkDefault "cat ${pki}/one.key";
          };
          system.services.connectivity = {
            imports = [top.self.modules.service.connectivity-server];
            idr.connectivity = {
              inherit domain;
              certificate = {
                cert = config.idr.secrets.tls-cert;
                certKey = config.idr.secrets.tls-key;
              };
              caFile = "${pki}/ca.pem";
              public.sources = ["${nodes.client.networking.primaryIPAddress}/32"];
              clients = {
                beta = {
                  natsPassword = {
                    secrets.TOKEN = config.idr.secrets.api-token;
                    template = "nats $TOKEN";
                  };
                  turnPassword = {
                    secrets.TOKEN = config.idr.secrets.api-token;
                    # coturn takes no line break, which the token has.
                    exec = ''printf %s "$TOKEN" | sha256sum | cut -d ' ' -f 1'';
                  };
                };
                alpha.natsPassword = config.idr.secrets.alpha-login;
              };
            };
          };
          # One for TURN alone.
          system.services.standalone = {
            imports = [top.self.modules.service.connectivity-server];
            idr.connectivity = {
              inherit domain;
              inherit (config.system.services.connectivity.idr.connectivity) certificate public;
              port = 3479;
              tlsPort = 5350;
              clients.tablet.turnPassword = config.idr.secrets.tablet-login;
            };
          };
          specialisation = let
            rotated.idr.secrets = {
              api-token.sopsFile = lib.mkForce (tokens + "/updated.enc.json");
              tls-cert.exec = "cat ${pki}/two.pem";
              tls-key.exec = "cat ${pki}/two.key";
            };
          in {
            rotated.configuration = rotated;
            # NATS alone has a third password.
            again.configuration = {
              imports = [rotated];
              system.services.connectivity.idr.connectivity.clients.beta.natsPassword.template = lib.mkForce "third $TOKEN";
            };
            stun.configuration = {
              imports = [rotated];
              system.services.connectivity.idr.connectivity.clients.beta.turnPassword = lib.mkForce null;
            };
          };
        };
      };

      testScript = let
        beta = nodes.server.system.services.connectivity.idr.connectivity.clients.beta;
        inherit (beta) endpoint;
        namespace = nodes.server.idr.network.addresses."connectivity-turn".ipv6;
      in ''
        import json
        import re
        import shlex

        server_address = "${nodes.server.networking.primaryIPAddress}"
        relay_address = "${namespace}"
        outsider = "192.168.1.200"
        turn_user_count = "${lib.getExe' guest.sqlite "sqlite3"} -readonly /var/lib/idr-coturn-connectivity-turn/turndb.sqlite 'SELECT count(*) FROM turnusers_lt'"

        def read(machine, path):
            # A password's file may end its line, as for the server.
            return machine.succeed(f"cat {path}").removesuffix("\n")

        def nats(user, password, command):
            return f"nats --no-context --server nats://${endpoint.domain}:${toString endpoint.natsPort} --tlsca ${endpoint.caFile} --user {user} --password {shlex.quote(password)} --timeout 5s {command}"

        def turn(user, password, arguments):
            return f"turnutils_uclient -c --no-even-port -x -u {user} -w {shlex.quote(password)} -z 20 {arguments} {server_address} 2>&1"

        def together(commands):
            script = " & ".join(f"timeout 40 {command} > /tmp/output-{index}" for index, command in enumerate(commands)) + " & wait"
            client.succeed(script.replace(" 2>&1 >", " >"), timeout=60)
            return [client.succeed(f"cat /tmp/output-{index}") for index in range(len(commands))]

        # The users of the group beta that each of the named passwords opens.
        def nats_accepts(passwords):
            return {f"{slot} {name}" for slot in "ab" for name, password in passwords.items()
                if client.execute(nats(f"beta-{slot}", password, "pub idr.connectivity.probe text"))[0] == 0}

        def turn_accepts(passwords):
            attempts = {f"{slot} {name}": turn(f"beta-{slot}", password, "-y -m 2 -n 5") for slot in "ab" for name, password in passwords.items()}
            return {name for name, output in zip(attempts, together(list(attempts.values()))) if "Total lost packets 0 (" in output}

        def listen(unit, user, password):
            client.succeed(f"systemd-run --unit={unit} " + nats(user, password, "sub 'idr.connectivity.>'"))
            client.wait_until_succeeds(f"journalctl -u {unit} | grep -F 'Subscribing on'")

        def heard(unit, message):
            client.wait_until_succeeds(f"journalctl -u {unit} -o cat | grep -Fx {message}", timeout=15)
            assert client.succeed(f"journalctl -u {unit} -o cat | grep -ci disconnect || true").strip() == "0"

        def lossless(output):
            assert "Total lost packets 0 (0.000000%)" in output, output

        def certificate(port):
            return client.succeed(f"echo | openssl s_client -connect {server_address}:{port} -CAfile ${endpoint.caFile} -verify_hostname ${endpoint.domain} -verify_return_error 2>/dev/null | openssl x509 -noout -subject")

        def pid(unit):
            return server.succeed(f"systemctl show -P MainPID {unit}").strip()

        def generations():
            return json.loads(server.succeed("cat /run/idr-coturn-connectivity-turn/status.json"))["content"]["generations"]

        start_all()
        server.wait_for_unit("connectivity.service")
        server.wait_for_unit("connectivity-turn.service")
        client.wait_for_unit("multi-user.target")
        old_nats = read(client, "${nodes.client.idr.secrets.beta-nats.path}")
        old_turn = read(client, "${nodes.client.idr.secrets.beta-turn.path}")
        alpha = read(client, "${nodes.client.idr.secrets.alpha-nats.path}")
        client.wait_until_succeeds(f"turnutils_stunclient {server_address} | grep -F ${nodes.client.networking.primaryIPAddress}", timeout=60)

        with subtest("groups exchange messages on the subjects of connectivity alone"):
            listen("alpha", "alpha-a", alpha)
            client.succeed(nats("beta-a", old_nats, "pub idr.connectivity.offer first"))
            heard("alpha", "first")
            for command in ["pub other.subject text", "sub --count 1 --wait 2s 'other.>'", "sub --count 1 --wait 2s '>'"]:
                _, output = client.execute(nats("beta-a", old_nats, command) + " 2>&1", timeout=20)
                assert "permissions violation" in output.lower(), output
            for user, password in [("beta-a", "wrong"), ("alpha-a", old_nats), ("other", old_nats)]:
                output = client.fail(nats(user, password, "pub idr.connectivity.offer refused") + " 2>&1")
                assert "authorization violation" in output.lower(), output
            client.fail("nats --no-context --server nats://${endpoint.domain}:${toString endpoint.natsPort} --tlsca ${endpoint.caFile} pub idr.connectivity.offer anonymous")

        with subtest("clients relay to each other over UDP, DTLS and TLS"):
            payload, messages = 256, 20
            transports = ["", "-S -p ${toString endpoint.tlsPort}", "-t -S -p ${toString endpoint.tlsPort} -z 50"]
            commands = [turn("beta-a", old_turn, f"-v -y -m 2 -l {payload} -n {messages} {transport}") for transport in transports]
            for transport, output in zip(transports, together(commands)):
                if transport.startswith("-t "):
                    # The client counts a TLS read as one message. It can contain
                    # several ChannelData frames. Control replies here are smaller.
                    frame = payload + 4
                    received = map(int, re.findall(r"response received: size=(\d+)", output))
                    assert sum(n for n in received if n % frame == 0) == 2 * messages * frame, output
                else:
                    lossless(output)
                assert f"Received relay addr: {relay_address}:" in output, output
            assert turn_accepts({"old": old_turn, "wrong": "wrong", "empty": ""}) == {"a old"}

        with subtest("a relay reaches nothing but the server's other relays"):
            addresses = [server_address, "2001:db8::1", "::1", "${nodes.server.idr.network.addresses.connectivity.ipv6}"]
            for output in together([turn("beta-a", old_turn, ("-X " if "." in address else "") + f"-e {address} -r 4222 -n 5") for address in addresses]):
                assert "error 4" in output, output
            # The relays' own address on another port, where an echo answers.
            for port in [29990, 3480]:
                server.succeed(f"systemd-run --unit=echo-{port} ip netns exec idr-connectivity-turn $(command -v turnutils_peer) -L {relay_address} -p {port}")
                server.wait_until_succeeds(f"ip netns exec idr-connectivity-turn ss -Hlun sport = :{port} | grep .", timeout=15)
            inside, outside = together([turn("beta-a", old_turn, f"-e {relay_address} -r {port} -n 20") for port in [29990, 3480]])
            lossless(inside)
            assert "Total lost packets 20 (100.000000%)" in outside, outside
            server.succeed("systemctl stop echo-29990 echo-3480")

        with subtest("only the configured sources reach the listeners, and nobody the other ports"):
            tcp = "nc -z -w 2 -s {} " + server_address + " {}"
            client.succeed("ping -c 1 -I " + outsider + " " + server_address)
            for port in [${toString endpoint.natsPort}, ${toString endpoint.tlsPort}]:
                client.succeed(tcp.format("${nodes.client.networking.primaryIPAddress}", port))
                client.fail(tcp.format(outsider, port))
            assert outsider not in client.execute(f"turnutils_stunclient -t 2000 -L {outsider} {server_address} 2>&1", timeout=10)[1]
            for port in [${toString endpoint.port}, 7777, 8222, 61000]:
                client.fail(tcp.format("${nodes.client.networking.primaryIPAddress}", port))

        with subtest("the collector reads the metrics of NATS and TURN"):
            metrics = "ip netns exec idr-connectivity curl --silent --fail http://127.0.0.1:7777/metrics"
            for name in ["gnatsd_varz_slow_consumers", "gnatsd_varz_connections", "gnatsd_varz_max_connections", "gnatsd_healthz_status"]:
                server.wait_until_succeeds(f"{metrics} | grep '^{name}{{'", timeout=60)
            server.succeed("grep '^idr_coturn_generations' /run/idr-coturn-connectivity-turn/metrics.prom")

        with subtest("a server without NATS passwords runs TURN alone"):
            lossless(client.succeed(turn("tablet-a", "tablet", "-y -m 2 -n 5 -p 3479")))
            server.succeed("systemctl is-active standalone")
            server.fail("systemctl show -P ExecStart standalone standalone-turn | grep nats-server")
            assert server.succeed("pgrep -c nats-server").strip() == "1"

        with subtest("a new password goes to the other user, and the sessions with the old one go on"):
            assert "one" in certificate(${toString endpoint.tlsPort})
            assert nats_accepts({"old": old_nats}) == {"a old"}
            before = [pid("connectivity"), generations()[0]["pid"]]
            listen("early", "beta-a", old_nats)
            client.succeed("systemd-run --unit=relayed " + turn("beta-a", old_turn, "-y -m 2 -n 2500").removesuffix(" 2>&1"))
            client.wait_until_succeeds("journalctl -u relayed -o cat | grep 'tot_recv_msgs=[1-9]'", timeout=30)
            server.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test", timeout=180)
            client.succeed("systemctl is-active relayed")
            new_nats = read(server, "${beta.natsPassword.path}")
            new_turn = read(server, "${beta.turnPassword.path}")
            assert new_nats != old_nats and new_turn != old_turn
            # NATS applies its configuration after it has the signal.
            client.wait_until_succeeds(nats("beta-b", new_nats, "pub idr.connectivity.offer second"), timeout=15)
            for unit in ["early", "alpha"]:
                heard(unit, "second")
            assert nats_accepts({"old": old_nats, "new": new_nats}) == {"a old", "b new"}
            assert turn_accepts({"old": old_turn, "new": new_turn, "empty": ""}) == {"a old", "b new"}
            assert "two" in certificate(${toString endpoint.tlsPort})
            client.wait_until_fails("systemctl is-active relayed", timeout=90)
            lossless(client.succeed("journalctl -u relayed -o cat"))

        with subtest("an old password expires, and its user stays unused"):
            listen("late", "beta-b", new_nats)
            assert int(server.succeed(turn_user_count)) == 2
            server.succeed("date -s '+2 days'")
            client.wait_until_succeeds("journalctl -u early -o cat | grep -i disconnect", timeout=60)
            assert nats_accepts({"old": old_nats, "new": new_nats}) == {"b new"}
            # NATS and coturn finish their reloads independently.
            server.wait_until_succeeds(f"test $({turn_user_count}) = 1", timeout=30)
            assert turn_accepts({"old": old_turn, "new": new_turn, "empty": ""}) == {"b new"}

        with subtest("the next password goes back to the first user, of NATS alone"):
            server.succeed("/run/booted-system/specialisation/again/bin/switch-to-configuration test", timeout=180)
            third_nats = read(server, "${beta.natsPassword.path}")
            client.wait_until_succeeds(nats("beta-a", third_nats, "pub idr.connectivity.offer third"), timeout=15)
            for unit in ["late", "alpha"]:
                heard(unit, "third")
            assert nats_accepts({"new": new_nats, "third": third_nats}) == {"a third", "b new"}
            assert turn_accepts({"new": new_turn}) == {"b new"}
            assert [pid("connectivity"), generations()[0]["pid"]] == before and len(generations()) == 1

        with subtest("removing the last TURN group clears the shared user database"):
            assert int(server.succeed(turn_user_count)) == 1
            server.succeed("/run/booted-system/specialisation/stun/bin/switch-to-configuration test", timeout=180)
            assert int(server.succeed(turn_user_count)) == 0
      '';
    });
  };
}
