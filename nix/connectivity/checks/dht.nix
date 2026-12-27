# DHT-only rendezvous. A bootstrap router refers the machines to a real
# libtorrent node. A proxy can damage individual records on the way back.
{
  top,
  guest,
  lib,
  server,
  domain,
  port,
  behindNat,
  gateway,
  serverNode,
}: let
  coturn = top.self.packages.${guest.stdenv.hostPlatform.system}.coturn;
  node =
    guest.writers.writePython3 "dht" {
      libraries = [guest.python3Packages.libtorrent-rasterbar];
    } ''
      import os
      import select
      import socket
      import struct
      import libtorrent as lt

      host = "${server}"
      storage = (host, 6883)
      strict = not os.path.exists("/run/corrupt")
      session = lt.session({
          "listen_interfaces": host + ":6883",
          "enable_upnp": False,
          "enable_natpmp": False,
          "enable_lsd": False,
          "dht_bootstrap_nodes": "",
          "dht_block_ratelimit": 100,
          "dht_enforce_node_id": strict,
      })
      full = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
      full.bind((host, 6880))
      router = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
      router.bind((host, 6881))
      proxy = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
      if not strict:
          proxy.bind((host, 6882))
      clients = {}
      while True:
          for sock in select.select([full, router, proxy], [], [])[0]:
              raw, source = sock.recvfrom(2048)
              packet = lt.bdecode(raw)
              tx = packet[b"t"]
              if source == storage:
                  receiver = clients.pop(tx, None)
                  if receiver:
                      reply = packet.get(b"r", {})
                      if b"sig" in reply and os.path.exists("/run/corrupt"):
                          reply[b"sig"] = bytes(64)
                          raw = lt.bencode(packet)
                          print("damaged", flush=True)
                      proxy.sendto(raw, receiver)
                  continue
              assert packet[b"ro"] == 1 and len(raw) <= 1024
              method = packet[b"q"]
              print(method.decode(), flush=True)
              if sock == full and method == b"put":
                  print("refused", flush=True)
                  error = {b"y": b"e", b"t": tx, b"e": [201, b"full"]}
                  sock.sendto(lt.bencode(error), source)
              elif sock != proxy:
                  # The preferred router issues tokens, but has no space
                  # for records and refers only to a private address.
                  dest, port = ("192.168.3.1", 6891) if sock == full else (
                      host, 6883 if strict else 6882)
                  referral = socket.inet_aton(dest) + struct.pack("!H", port)
                  answer = {b"id": b"r"*20, b"nodes": b"s"*20 + referral}
                  if sock == full and method == b"get":
                      answer[b"token"] = b"token"
                  sock.sendto(lt.bencode({b"r": answer, b"t": tx, b"y": b"r"}),
                              source)
              else:
                  if method == b"put":
                      item = packet[b"a"]
                      with open("/run/records", "ab") as log:
                          log.write(item[b"v"].hex().encode() + b"\n")
                  clients[tx] = source
                  proxy.sendto(raw, storage)
    '';
  grant = {
    psk.path = "/run/grant";
    previousPsk.path = "/run/previous";
    ports = [port];
  };
  echo = guest.writers.writePython3 "echo" {} ''
    import socket

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("", ${toString port}))
    while True:
        data, sender = sock.recvfrom(2048)
        sock.sendto(data, sender)
  '';
  participant = lan: host: group: {nodes, ...}: let
    relay = name: nodes.server.system.services.${name}.idr.connectivity.clients.${group}.endpoints.turn;
  in {
    imports = [(behindNat lan host)];
    environment.systemPackages = [guest.socat];
    idr.connectivity = {
      listenPort =
        if host == 3
        then 61010
        else 61009;
      stun.public = {inherit domain;};
      stun.internal = lib.mkIf (lan == 3) {
        domain = "192.168.3.1";
        priority = 10;
      };
      # The caller can use only the backup. The listener must learn
      # which equal-priority server to try through the encrypted record.
      turn =
        if host == 3
        then {west = relay "backup";}
        else
          {
            public = relay "connectivity" // {priority = 10;};
          }
          // lib.optionalAttrs (lan == 2) {
            another =
              relay "connectivity"
              // {
                port = 3491;
                tlsPort = 5351;
              };
            shared = relay "backup";
          };
      dht = {
        enable = true;
        bootstrap = {
          preferred = {
            inherit domain;
            priority = 10;
            port = 6880;
          };
          local = {inherit domain;};
        };
      };
    };
  };
  caller = host: name: {
    imports = [(participant 3 host "beta")];
    idr.connectivity.peers.demo = grant // {dhtClient = name;};
  };
in {
  imports = [top.self.modules.nixosTest.sops-key];
  name = "connectivity-dht";
  globalTimeout = 10 * 60;
  defaults._module.args.inputs = top.inputs;
  nodes = {
    server = {config, ...}: {
      imports = [(serverNode ["connectivity" "backup"])];
      idr.network.physical.extraInputRules = "udp dport 6880-6883 accept";
      systemd.services.dht = config.idr.network.physical.units.service {
        serviceConfig.ExecStart = node;
      };
    };
    east = gateway 2 "203.0.113.2";
    west = {
      imports = [(gateway 3 "203.0.113.3")];
      networking.firewall.allowedUDPPorts = [3478];
      systemd.services.stun = {
        wantedBy = ["multi-user.target"];
        after = ["network-online.target"];
        wants = ["network-online.target"];
        serviceConfig.ExecStart = "${lib.getExe' coturn "turnserver"} -n --stun-only --listening-ip=192.168.3.1 --no-tcp --no-tls --log-file=stdout --pidfile=/run/stun.pid";
      };
    };
    alpha = {config, ...}: {
      imports = [(participant 2 2 "alpha")];
      systemd.services.echo = config.idr.network.physical.units.service {
        wantedBy = ["multi-user.target"];
        serviceConfig.ExecStart = echo;
      };
      idr.connectivity.publish.demo =
        grant
        // {
          dhtClients = {
            laptop = true;
            tablet = true;
          };
        };
    };
    beta = caller 2 "laptop";
    gamma = caller 3 "tablet";
  };
  testScript = ''
    import json
    import time
    from datetime import timedelta

    participants = [alpha, beta, gamma]

    def status(machine):
        return json.loads(machine.succeed("idr-connectivity status"))

    def reached(machine, transport):
        state = status(machine)
        assert state["rendezvous"] == "disabled"
        return any(p["available"] and p["transport"] == transport for p in state["paths"])

    def echo(machine):
        [address] = json.loads(machine.succeed("cat /run/idr-connectivity/peers.json"))["peers"]["demo"]
        machine.wait_until_succeeds(
            f"echo {machine.name} | ip netns exec physical socat -t1 - UDP4:{address}:${toString port} | grep -Fx {machine.name}",
            timeout=timedelta(seconds=15))
        return address

    def rotate(machine, previous):
        machine.succeed(f"cp /tmp/shared/{previous} /run/previous", "cp /tmp/shared/new /run/grant",
                        "systemctl reload idr-connectivity.service")

    def queries():
        return int(server.succeed("journalctl -u dht -o cat | grep -Ecx 'find_node|get|put'"))

    start_all()
    for service in ["connectivity", "backup"]:
        server.wait_until_succeeds(f"""grep -F '"state":"current"' /run/idr-coturn-{service}-turn/status.json""")
    server.succeed("touch /run/corrupt", "systemctl start dht",
                   "head -c 32 /dev/urandom | base64 > /tmp/shared/old",
                   "head -c 32 /dev/urandom | base64 > /tmp/shared/new")
    server.wait_until_succeeds("ip netns exec physical ss -Hlun sport = :6883 | grep .")
    west.wait_until_succeeds("ss -Hlun sport = :3478 | grep .")
    west.succeed(
        "nft add table inet referrals",
        "nft 'add chain inet referrals incoming { type filter hook input priority -10; }'",
        "nft add rule inet referrals incoming ip daddr 192.168.3.1 udp dport 6891 counter",
        "nft 'add chain inet referrals outgoing { type filter hook output priority 0; }'",
        "nft add rule inet referrals outgoing udp sport 3478 udp dport 61009 @th,64,16 0x0101 counter",
    )
    for machine in participants:
        key = "new" if machine == gamma else "old"
        machine.succeed(f"cp /tmp/shared/{key} /run/grant", "cp /run/grant /run/previous", "touch /run/servers-ready")
    for machine in participants:
        machine.wait_for_unit("idr-connectivity.service")
    alpha.wait_for_unit("echo.service")

    with subtest("a refused publication falls through and damaged signatures supply no candidates"):
        server.wait_until_succeeds("journalctl -u dht -o cat | grep -Fx damaged", timeout=timedelta(seconds=40))
        server.succeed("journalctl -u dht -o cat | grep -Fx refused")
        retry(lambda _: all(status(m)["dht"]["lastLookupBootSeconds"] is not None for m in participants),
              timeout=timedelta(seconds=25))
        for machine in participants:
            state = status(machine)
            assert state["dht"]["candidates"] == 0 and not state["paths"], state
            assert state["turnServer"] is None

    with subtest("a private STUN reply leaves the public mapping available for punching"):
        server.succeed("rm /run/corrupt")
        retry(lambda _: reached(beta, "punched"), timeout=timedelta(seconds=60))
        first = echo(beta)
        west.succeed("nft list chain inet referrals outgoing | grep -E 'counter packets [1-9]'")
        assert status(beta)["stunServers"]["ipv4"] == "public"
        west.succeed("nft list chain inet referrals incoming | grep -F 'counter packets 0 '")
        assert not status(gamma)["paths"]
        records = server.succeed("cat /run/records").splitlines()
        assert records and len({len(v) for v in records}) == 1
        for machine in participants:
            ident = json.loads(machine.succeed("cat /run/idr-connectivity/advert.json"))["identity"]
            assert not any(ident in v or b"demo" in bytes.fromhex(v) for v in records)

    with subtest("one group serves both names during rotation, including a caller that needs TURN"):
        west.succeed(
            "nft add table inet outage",
            "nft 'add chain inet outage forward { type filter hook forward priority 0; }'",
            "nft add rule inet outage forward ip saddr 192.168.3.3 ip daddr != ${server} drop",
            "nft add rule inet outage forward ip daddr 192.168.3.3 ip saddr != ${server} drop",
        )
        pid = alpha.succeed("systemctl show -P MainPID idr-connectivity")
        rotate(alpha, "old")
        retry(lambda _: reached(gamma, "relay"), timeout=timedelta(seconds=90))
        assert status(gamma)["turnServer"] == "west"
        assert status(alpha)["turnServer"] == "shared"
        alpha.wait_until_succeeds("grep -F 'idr_connectivity_recovery_actions_total{action=\"relay_match\"}' /run/idr-connectivity/metrics.prom",
                                  timeout=timedelta(seconds=20))
        alpha.succeed("grep -F 'idr_connectivity_dht_results_total' /run/idr-connectivity/metrics.prom")
        alpha.fail("idr-connectivity diagnose | grep -F 'TURN another '")
        echo(gamma)
        assert echo(beta) == first
        assert pid == alpha.succeed("systemctl show -P MainPID idr-connectivity")
        rotate(beta, "new")
        rotate(alpha, "new")
        west.succeed("nft delete table inet outage")
        retry(lambda _: all(reached(m, "punched") and status(m)["turnServer"] is None for m in participants),
              timeout=timedelta(seconds=70))
        echo(gamma)

    with subtest("confirmed paths need no DHT work and outlive the DHT"):
        retry(lambda _: all(status(m)["dht"]["searching"] == 0 for m in participants), timeout=timedelta(seconds=15))
        before = queries()
        beta.succeed("systemctl reload idr-connectivity")
        time.sleep(10)
        assert queries() == before
        server.succeed("systemctl stop dht")
        assert echo(beta) == first
        echo(gamma)

    with subtest("both public ports change while the DHT is down"):
        for gateway, public, port in [(east, "203.0.113.2", 49101), (west, "203.0.113.3", 49102)]:
            gateway.succeed(
                "nft add table ip rebound",
                "nft 'add chain ip rebound outgoing { type nat hook postrouting priority srcnat - 5; }'",
                f"nft add rule ip rebound outgoing oifname eth1 udp sport 61009 snat to {public}:{port}",
                "nft 'add chain ip rebound incoming { type filter hook prerouting priority -105; }'",
                "nft add rule ip rebound incoming iifname eth1 udp dport 61009 drop",
                "${lib.getExe' guest.conntrack-tools "conntrack"} -D -p udp --orig-port-src 61009",
            )
        for machine, port in [(alpha, 49101), (beta, 49102)]:
            machine.wait_until_succeeds(f"""grep -F '"port":{port}' /run/idr-connectivity/advert.json""",
                                        timeout=timedelta(seconds=45))
        # The returning router points directly at a node enforcing BEP 42.
        server.succeed("systemctl start dht")
        for machine, port in [(alpha, 49102), (beta, 49101)]:
            machine.wait_until_succeeds(f"""grep -F '"port":{port}' /run/idr-connectivity/paths.json""",
                                        timeout=timedelta(seconds=80))
        assert echo(beta) == first
        echo(gamma)
  '';
}
