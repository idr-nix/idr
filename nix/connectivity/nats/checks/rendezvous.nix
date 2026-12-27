# Clients of idr-rendezvous and NATS servers on one machine.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    haskellPackages = pkgsLinux.callPackage ../../../haskell/package-set.nix {};
    client = pkgsLinux.writers.writeHaskellBin "rendezvous-client" {
      inherit (haskellPackages) ghc;
      libraries = with haskellPackages; [async bytestring directory stm text (callPackage ../. {})];
      threadedRuntime = true;
    } (builtins.readFile ./client.hs);
    certificates = pkgsLinux.runCommand "rendezvous-test-certificates" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      mkdir $out
      cd $out
      new="-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650"
      for name in ca other; do
        openssl req -x509 $new -keyout $name.key -out $name.crt -subj "/CN=$name" \
          -addext keyUsage=critical,keyCertSign
      done
      openssl req -x509 $new -CA ca.crt -CAkey ca.key -keyout server.key -out server.crt -subj /CN=server \
        -addext subjectAltName=DNS:nats.test -addext basicConstraints=critical,CA:FALSE
    '';
    tls = extra: ''
      tls { cert_file: "${certificates}/server.crt", key_file: "${certificates}/server.key" ${extra} }
    '';
    servers = {
      main = {
        port = 4222;
        config = tls "";
      };
      first = {
        port = 4224;
        config = tls ", handshake_first: true";
      };
      plain = {
        port = 4223;
        config = "";
      };
      small = {
        port = 4226;
        config = tls "" + "\nmax_payload: 16";
      };
    };
    clients = {
      beta = ["nats.test" "4222" "" "${certificates}/ca.crt"];
      # Trusts the machine's certificates.
      gamma = ["nats.test" "4222" "" ""];
      first = ["nats.test" "4224" "first" ""];
      plain = ["nats.test" "4223" "" ""];
      misnamed = ["wrong.test" "4222" "" ""];
      untrusting = ["nats.test" "4222" "" "${certificates}/other.crt"];
      injected = ["nats.test" "4225" "" ""];
      refused = ["nats.test" "4222" "" ""];
      fallback = ["nats.test" "4226 4222" "" ""];
    };
  in {
    checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      connectivity-rendezvous = pkgs.testers.runNixOSTest {
        name = "connectivity-rendezvous";

        nodes.machine = {
          environment.systemPackages = [pkgsLinux.natscli pkgsLinux.openssl];
          networking.hosts."127.0.0.1" = ["nats.test" "wrong.test"];
          security.pki.certificateFiles = ["${certificates}/ca.crt"];
          systemd.services =
            lib.mapAttrs' (name: server:
              lib.nameValuePair "nats-${name}" {
                serviceConfig = {
                  ExecStart = "${lib.getExe pkgsLinux.nats-server} --trace --config /run/nats/${name}.conf";
                  ExecReload = "${lib.getExe' pkgsLinux.coreutils "kill"} -HUP $MAINPID";
                };
              })
            servers
            // lib.mapAttrs' (name: arguments:
              lib.nameValuePair "client-${name}" {
                serviceConfig.ExecStart = lib.escapeShellArgs ([(lib.getExe client) "/run/clients/${name}"] ++ arguments);
              })
            clients
            // {
              nats-injected.serviceConfig.ExecStart = "${lib.getExe pkgsLinux.socat} TCP-LISTEN:4225,fork,reuseaddr EXEC:${pkgsLinux.writers.writeNu "injected" ''
                print --no-newline "INFO {\"tls_required\":true}\r\nINFO {}\r\n"
                sleep 5sec
              ''}";
            };
          systemd.tmpfiles.rules =
            lib.mapAttrsToList (name: server: "C /run/nats/${name}.conf - - - - ${pkgsLinux.writeText "${name}.conf" ''
              listen: "127.0.0.1:${toString server.port}"
              ${server.config}
              include "users.conf"
            ''}")
            servers
            ++ map (name: "d /run/clients/${name}") (lib.attrNames clients);
        };

        testScript = ''
          def journal(unit, text):
              return f"journalctl -u {unit} -o cat | grep -F -- '{text}'"

          def users(a, b):
              allowed = 'permissions: { publish: "idr.connectivity.*", subscribe: { allow: "idr.connectivity.*", deny: "idr.connectivity.denied" } }'
              entries = "".join(f'{{ user: "beta-{user}", password: "{password}", {allowed} }}\n' for user, password in [("a", a), ("b", b)])
              machine.succeed(f"cat > /run/nats/users.conf <<'EOF'\nauthorization {{ users: [\n{entries}] }}\nEOF")

          def write(client, name, text):
              machine.succeed(f"printf '%s\\n' '{text}' > /run/clients/{client}/new && mv /run/clients/{client}/new /run/clients/{client}/{name}")

          def arrives(client, subject, payload):
              machine.wait_until_succeeds(journal(f"client-{client}", f"message idr.connectivity.{subject} {payload}"), timeout=60)

          def status(client, text, timeout=60):
              machine.wait_until_succeeds(journal(f"client-{client}", f"status {text}"), timeout=timeout)

          machine.wait_for_unit("multi-user.target")
          one, two, three, unused = [machine.succeed("openssl rand -hex 24").strip() for _ in range(4)]
          users(one, unused)
          for name in ["beta", "gamma", "first", "plain", "misnamed", "untrusting", "injected", "fallback"]:
              write(name, "password", one)
              write(name, "subjects", f"idr.connectivity.{name}")
          write("refused", "password", three)
          write("beta", "publish", "idr.connectivity.gamma from-beta")
          write("gamma", "publish", "idr.connectivity.beta from-gamma")
          write("first", "publish", "idr.connectivity.denied nothing")
          machine.succeed("systemctl start nats-{main,first,plain,injected,small}")
          for port in [4222, 4223, 4224, 4225, 4226]:
              machine.wait_until_succeeds(f"ss -Hltn 'sport = :{port}' | grep .")
          machine.succeed("systemctl start client-{beta,gamma,first,plain,misnamed,untrusting,injected,refused}")

          with subtest("a server that expects TLS first"):
              status("first", "connected")
              # It stops answering while the rest of the test runs.
              machine.succeed("systemctl kill --signal=STOP nats-first")

          with subtest("messages pass in both directions"):
              arrives("gamma", "gamma", "from-beta")
              arrives("beta", "beta", "from-gamma")
              invocations = machine.succeed("systemctl show -P InvocationID client-beta client-gamma")

          with subtest("a broker that cannot carry an introduction gives way to the next"):
              write("fallback", "publish", "idr.connectivity.gamma over-sixteen-bytes")
              machine.succeed("systemctl start client-fallback")
              status("fallback", "limit")
              arrives("gamma", "gamma", "over-sixteen-bytes")
              machine.succeed("systemctl stop client-fallback")

          with subtest("no password goes to a server that is not the right one"):
              status("misnamed", "certificate")
              status("untrusting", "certificate")
              status("plain", "tls")
              status("injected", "protocol")
              machine.fail(journal("nats-plain", "CONNECT"))
              machine.fail("journalctl -u client-misnamed -u client-untrusting -u client-plain -u client-injected -o cat | grep -F connected")

          with subtest("a wrong password is retried slowly"):
              status("refused", "auth")
              machine.fail(journal("client-refused", "status connected"))
              rounds = int(machine.succeed("journalctl -u client-refused -o cat | grep -Fxc 'status auth'"))
              assert rounds <= 6, rounds

          with subtest("subscriptions follow the list, and invalid subjects are skipped"):
              write("beta", "subjects", "idr.connectivity.moved\nidr.connectivity.*\nidr.connectivity.denied")
              write("gamma", "publish", "idr.connectivity.moved after-move")
              arrives("beta", "moved", "after-move")
              status("beta", "subject")
              status("beta", "permission")
              machine.succeed(journal("nats-main", "UNSUB"))
              machine.fail(journal("nats-main", "SUB idr.connectivity.*"))

          with subtest("a message over the limit is dropped and the next one arrives"):
              nats = f"nats --server tls://nats.test:4222 --user beta-a --password {one}"
              machine.succeed(f"head -c 100000 /dev/zero | tr '\\0' x | {nats} pub idr.connectivity.moved --force-stdin")
              status("beta", "payload")
              machine.succeed(f"{nats} pub idr.connectivity.moved after-large")
              arrives("beta", "moved", "after-large")

          with subtest("a password rotates without a restart"):
              users(one, two)
              machine.succeed("systemctl reload nats-main")
              for name in ["beta", "gamma"]:
                  write(name, "previous", one)
                  write(name, "password", two)
              users(three, two)
              machine.succeed("systemctl reload nats-main")
              write("gamma", "publish", "idr.connectivity.moved after-rotation")
              arrives("beta", "moved", "after-rotation")
              machine.fail(f"{nats} pub idr.connectivity.moved refused")
              machine.fail("journalctl -u client-beta -u client-gamma -o cat | grep -Fx 'status auth'")

          with subtest("clients return after the server restarts"):
              machine.succeed("systemctl restart nats-main")
              write("gamma", "publish", "idr.connectivity.moved after-restart")
              arrives("beta", "moved", "after-restart")
              assert machine.succeed("systemctl show -P InvocationID client-beta client-gamma") == invocations

          with subtest("a connection without a sign of life ends"):
              status("first", "stale", timeout=90)

          for secret in [one, two, three]:
              machine.fail(f"journalctl -u 'client-*' -o cat | grep -F {secret}")
        '';
      };
    };
  };
}
