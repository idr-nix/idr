top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    addresses = {
      alpha = ["2600:ffff::1" "45.0.0.1"];
      beta = ["2600:ffff::2" "45.0.0.2"];
    };
  in {
    checks.mesh-transport = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-transport";
      nodes =
        lib.mapAttrs (name: publicAddresses: {
          idr.network.physical.enable = name == "beta";
          idr.network.wireguardMTU = {
            enable = true;
            maxPathMTU = 1460;
            interfaces.mesh-app.maxPathMTU = 1500;
            interfaces.unused.enable = false;
          };
          idr.mesh.publicAddresses = lib.mkForce [];
          # Discovery excludes documentation prefixes; these aliases stay on the test LAN.
          networking.interfaces.eth1 = {
            ipv4.addresses = [
              {
                address = builtins.elemAt publicAddresses 1;
                prefixLength = 24;
              }
            ];
            ipv6.addresses = [
              {
                address = builtins.head publicAddresses;
                prefixLength = 64;
              }
            ];
          };
          boot.kernel.sysctl."net.ipv6.conf.eth1.keep_addr_on_down" = 1;
        })
        addresses;

      testScript =
        meshFixture.script
        + ''
          import base64
          import shlex

          setup_mesh()
          addresses = json.loads('${builtins.toJSON addresses}')

          def registration_query(name):
              return admin + f"get {scope}{instances[name]['id']}/instances/ --prefix --write-out=json"

          def registration(name):
              entries = json.loads(alpha.succeed(registration_query(name)))["kvs"]
              assert len(entries) == 1
              return entries[0]

          def wait_addresses(name, expected):
              predicate = shlex.quote(".state.publicAddresses == " + json.dumps(expected))
              members[name].wait_until_succeeds(
                  "jq -e " + predicate + " /run/idr-mesh-addresses/addresses.json",
                  timeout=30,
              )
              predicate = shlex.quote(
                  ".count == 1 and (.kvs[0].value | @base64d | fromjson | .publicAddresses) == "
                  + json.dumps(expected)
              )
              alpha.wait_until_succeeds(registration_query(name) + " | jq -e " + predicate, timeout=60)

          def underlay(machine, *commands):
              prefix = "ip netns exec physical " if machine == beta else ""
              return machine.succeed(*(prefix + cmd for cmd in commands))

          assert underlay(beta, "sysctl -n net.ipv6.conf.eth1.keep_addr_on_down").strip() == "1"

          def packets(family):
              result = json.loads(underlay(client, f"nft -j list counter inet mesh_test_transport {family}"))
              return next(entry["counter"]["packets"] for entry in result["nftables"] if "counter" in entry)

          with subtest("discover public addresses, prefer IPv6, and carry application traffic"):
              for name in members:
                  wait_addresses(name, addresses[name])
              records = {
                  name: json.loads(base64.b64decode(registration(name)["value"]))
                  for name in members
              }
              client_name = min(records, key=lambda name: base64.b64decode(records[name]["publicKey"]))
              server_name = instances[client_name]["peer"]
              client, server = members[client_name], members[server_name]
              port = records[server_name]["port"]
              underlay(client,
                  "nft add table inet mesh_test_transport",
                  "nft 'add chain inet mesh_test_transport output { type filter hook output priority -50; policy accept; }'",
              )
              for family in ["ipv4", "ipv6"]:
                  underlay(client,
                      f"nft add counter inet mesh_test_transport {family}",
                      f"nft add rule inet mesh_test_transport output meta nfproto {family} udp dport {port} counter name {family}",
                  )
              underlay(server,
                  "nft add table inet mesh_test_transport",
                  "nft 'add chain inet mesh_test_transport input { type filter hook input priority -50; policy accept; }'",
                  f"nft add rule inet mesh_test_transport input ip daddr {addresses[server_name][1]} udp dport 30000-32767 drop",
              )
              client.wait_until_succeeds(request(server_name), timeout=90)
              assert packets("ipv6") > 0
              ipv4_before = packets("ipv4")
              pids = {
                  name: machine.succeed("systemctl show app.service --property=MainPID --value")
                  for name, machine in members.items()
              }

          def peer_route(machine):
              peer = machine.succeed("ip netns exec idr-mesh-app wg show idr-mesh allowed-ips").split()[1].split("/")[0]
              return f"ip -n idr-mesh-app -j -6 route get {peer}"

          def wait_size(machine, lookup, condition, timeout=30, traffic=None):
              transfer = f"{traffic} > /dev/null && " if traffic else ""
              machine.wait_until_succeeds(
                  f"{transfer}({lookup}; ip -n idr-mesh-app -j link show dev idr-mesh) | "
                  f"jq -es '(.[0][0].metrics[0].mtu // .[1][0].mtu) | {condition}'",
                  timeout=timeout,
              )

          with subtest("follow the physical uplink without changing the workload interface"):
              beta.succeed("jq -e '[.wireguardMTU[] | [.namespace, .maxPathMTU]] == [[\"app\", 1500]]' /etc/idr-network/config.json")
              remote = peer_route(beta)
              underlay(beta, "ip link set dev eth1 mtu 1400")
              wait_size(beta, remote, ". == 1320")
              beta.succeed("ip -n idr-mesh-app link show dev idr-mesh | grep 'mtu 1420 '")
              peer = json.loads(beta.succeed(remote))[0]["dst"]

              def repair_without_uplink_lookup(_):
                  before = json.loads(beta.succeed("idr-network status"))["observed"]["wireguardMTU"]
                  beta.succeed(f"ip -n idr-mesh-app -6 route del {peer} dev idr-mesh metric 1")
                  wait_size(beta, remote, ". == 1320")
                  after = json.loads(beta.succeed("idr-network status"))["observed"]["wireguardMTU"]
                  return after["changes"] == before["changes"] + 1 and after["lookups"] == before["lookups"]

              # A periodic full scan can coincide with the repair.
              retry(repair_without_uplink_lookup, timeout_seconds=20)
              underlay(beta, "ip link set dev eth1 mtu 1500")
              wait_size(beta, remote, ". == 1420")

          with subtest("detect a silent upstream limit and restore the direct path"):
              route = peer_route(client)
              outer = addresses[server_name][0]
              host_route = f"{outer}/128 dev eth1"
              large = request(server_name) + (" -H 'X-Pad: " + "p" * 600 + "'") * 4
              underlay(client, f"ip -6 route add {host_route} mtu 1440")
              wait_size(client, route, ". == 1360")
              assert client.succeed(request(server_name)).strip() == server_name
              # The upstream drops outer packets over 1400 bytes without
              # sending Packet Too Big. IPv6 length excludes its 40-byte header.
              underlay(client,
                  "nft add table ip6 mesh_test_mtu",
                  "nft 'add chain ip6 mesh_test_mtu out { type filter hook output priority -60; policy accept; }'",
                  f"nft 'add rule ip6 mesh_test_mtu out ip6 daddr {outer} udp dport {port} ip6 length > 1360 counter drop'",
                  f"ip -6 route del {host_route}",
              )
              wait_size(client, route, ". >= 1280 and . <= 1320", timeout=45)
              learned = json.loads(client.succeed(route))[0]["metrics"][0]["mtu"]
              # A temporarily tighter local route must not erase the upstream limit.
              underlay(client, f"ip -6 route add {host_route} mtu 1360")
              wait_size(client, route, ". == 1280")
              underlay(client, f"ip -6 route del {host_route}")

              def retained_limit(_):
                  current = json.loads(client.succeed(route))[0]["metrics"][0]["mtu"]
                  assert current <= learned, (current, learned)
                  return current == learned

              retry(retained_limit, timeout_seconds=30)
              client.succeed("systemctl restart idr-networkd.service")
              assert json.loads(client.succeed(route))[0]["metrics"][0]["mtu"] == learned
              assert client.succeed(large).strip() == server_name
              assert "counter packets 0 " not in underlay(client, "nft list chain ip6 mesh_test_mtu out")
              underlay(client, "nft delete table ip6 mesh_test_mtu")
              wait_size(client, route, ". == 1420", timeout=110)
              assert client.succeed(large).strip() == server_name

          with subtest("fail over established traffic when the preferred address fails its UDP health check"):
              underlay(server,
                  "nft flush chain inet mesh_test_transport input",
                  f"nft add rule inet mesh_test_transport input ip6 daddr {addresses[server_name][0]} udp dport 30000-32767 drop",
              )
              client.wait_until_succeeds(request(server_name), timeout=60)
              assert packets("ipv4") > ipv4_before
              # One scan observes the move and another sees fresh traffic on it.
              wait_size(client, route, ". == 1440", timeout=70, traffic=request(server_name))
              assert json.loads(base64.b64decode(registration(server_name)["value"]))["publicAddresses"] == addresses[server_name]

          with subtest("probe the larger IPv4 transport even when its uplink also has a smaller route"):
              host_route = f"{addresses[server_name][1]}/32 dev eth1"
              underlay(client,
                  "nft add table ip mesh_test_mtu",
                  "nft 'add chain ip mesh_test_mtu out { type filter hook output priority -60; policy accept; }'",
                  f"nft 'add rule ip mesh_test_mtu out udp dport {port} ip length > 1400 drop'",
                  f"ip route add {host_route} mtu 1492",
              )
              wait_size(client, route, ". >= 1280 and . <= 1340")
              assert client.succeed(large).strip() == server_name
              underlay(client, "nft delete table ip mesh_test_mtu", f"ip route del {host_route}")
              wait_size(client, route, ". == 1440")

          with subtest("preserve an independent IPv6 route limit when the uplink grows"):
              underlay(client, f"ip route add {host_route} mtu 1460")
              wait_size(client, route, ". == 1400")
              ip = "ip -n idr-mesh-app -6 route"
              other = "fd00:ffff::2/128"
              client.succeed(f"{ip} add {other} dev idr-mesh mtu 1420")
              underlay(client, f"ip route del {host_route}")
              wait_size(client, route, ". == 1420")
              client.succeed(f"{ip} show exact {other} | grep 'mtu 1420'")
              client.succeed(f"{ip} change {other} dev idr-mesh mtu lock 1420")
              wait_size(client, route, ". == 1440")
              client.succeed(f"{ip} show exact {other} | grep 'mtu lock 1420'", f"{ip} del {other} dev idr-mesh")
              assert client.succeed(large).strip() == server_name

          with subtest("refresh discovery after an uplink disconnects and reconnects"):
              underlay(server, "ip link set eth1 down")
              server.wait_until_succeeds("jq -e '.state.publicAddresses == []' /run/idr-mesh-addresses/addresses.json", timeout=30)
              underlay(server, "ip link set eth1 up")
              wait_addresses(server_name, addresses[server_name])
              client.wait_until_succeeds(request(server_name), timeout=60)

          with subtest("update remote endpoints and local sources without restarting the application"):
              for name in [server_name, client_name]:
                  previous = addresses[name][1]
                  replacement = previous.rsplit(".", 1)[0] + "." + str(int(previous.rsplit(".", 1)[1]) + 10)
                  underlay(members[name],
                      f"ip address del {previous}/24 dev eth1",
                      f"ip address add {replacement}/24 dev eth1",
                  )
                  addresses[name][1] = replacement
                  wait_addresses(name, addresses[name])
                  client.wait_until_succeeds(request(server_name), timeout=60)
              endpoint = server.succeed("ip netns exec idr-mesh-app wg show idr-mesh endpoints").split()[1]
              assert endpoint.rsplit(":", 1)[0] == addresses[client_name][1]

          with subtest("ignore host WireGuard link and mesh namespace address changes"):
              wait_mesh_idle(client)
              file_before = client.succeed("stat -c '%i:%y' /run/idr-mesh-addresses/addresses.json")
              revision_before = registration(client_name)["mod_revision"]
              collector_before = collections(client)
              underlay(client,
                  "ip link add mesh-test type wireguard",
                  "ip link set mesh-test up",
                  "ip link set mesh-test netns idr-mesh-app",
                  "ip -n idr-mesh-app address add fd00:ffff::1/128 dev mesh-test",
                  "ip -n idr-mesh-app link del mesh-test",
              )
              retry(lambda _: collections(client) != collector_before, timeout_seconds=30)
              wait_mesh_idle(client)
              assert client.succeed("stat -c '%i:%y' /run/idr-mesh-addresses/addresses.json") == file_before
              assert registration(client_name)["mod_revision"] == revision_before
              for name, machine in members.items():
                  assert machine.succeed(request(instances[name]["peer"])).strip() == instances[name]["peer"]
                  assert machine.succeed(
                      "systemctl show app.service --property=MainPID --value"
                  ) == pids[name]
        '';
    });

    checks.mesh-transport-source = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      sources = {
        alpha = "10.20.0.1";
        beta = "10.20.0.2";
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-transport-source";
      nodes =
        lib.mapAttrs (_: address: {
          networking.interfaces.eth1.ipv4.addresses = [
            {
              inherit address;
              prefixLength = 24;
            }
          ];
        })
        sources;

      testScript =
        meshFixture.script
        + ''
          import base64
          import shlex
          import time

          sources = json.loads('${builtins.toJSON sources}')
          start_all()
          for name, machine in members.items():
              machine.wait_for_unit("multi-user.target")
              destination = instances[instances[name]["peer"]]["address"]
              machine.succeed(
                  f"ip route add {destination}/32 dev eth1 src {sources[name]} table 100",
                  "ip rule add priority 100 ipproto udp lookup 100",
              )
          setup_mesh()

          public_keys = {
              name: machine.succeed("cat /run/idr-mesh-keys/app/public-key").strip()
              for name, machine in members.items()
          }
          client_name = min(public_keys, key=lambda name: base64.b64decode(public_keys[name]))
          server_name = instances[client_name]["peer"]
          client, server = members[client_name], members[server_name]
          old_source = sources[client_name]
          new_source = "10.20.0.10"
          destination = instances[server_name]["address"]

          def registration_revision():
              result = json.loads(alpha.succeed(
                  admin + f"get {scope}{instances[client_name]['id']}/instances/ --prefix --write-out=json"
              ))
              assert len(result["kvs"]) == 1
              return result["kvs"][0]["mod_revision"]

          with subtest("establish traffic with fixed advertisements and a private source address"):
              client.wait_until_succeeds(request(server_name), timeout=90)
              for machine in members.values():
                  machine.succeed(
                      "jq -e '.wireguardMTU == []' /etc/idr-network/config.json",
                      "idr-network status | jq -e '.observed.wireguardMTU | .devices == 0 and .rounds == 0'",
                  )
              server.wait_until_succeeds(
                  "ip netns exec idr-mesh-app wg show idr-mesh endpoints | grep -F " + shlex.quote(old_source + ":"),
                  timeout=60,
              )
              wait_mesh_idle(client)
              addresses_before = json.loads(client.succeed("cat /run/idr-mesh-addresses/addresses.json"))["state"]
              assert addresses_before["publicAddresses"] == [instances[client_name]["address"]]
              assert old_source in addresses_before["localAddresses"]
              revision_before = registration_revision()
              pids = {
                  name: machine.succeed("systemctl show app.service --property=MainPID --value")
                  for name, machine in members.items()
              }

          with subtest("refresh UDP sessions after only the local source address changes"):
              changed = time.monotonic()
              client.succeed(
                  f"ip address add {new_source}/24 dev eth1",
                  f"ip route replace {destination}/32 dev eth1 src {new_source} table 100",
                  f"ip address del {old_source}/24 dev eth1",
                  f"ping -c 1 -W 3 -I {new_source} {destination}",
              )
              server.succeed(f"ping -c 1 -W 3 {instances[client_name]['address']}")
              client.wait_until_succeeds(request(server_name), timeout=60)
              assert time.monotonic() - changed < 60
              endpoint = server.succeed("ip netns exec idr-mesh-app wg show idr-mesh endpoints").split()[1]
              assert endpoint.rsplit(":", 1)[0] == new_source
              # The kernel may move to the new source before the collector records it.
              client.wait_until_succeeds(
                  "jq -e " + shlex.quote(f'(.state.localAddresses | index("{new_source}")) != null and (.state.localAddresses | index("{old_source}")) == null')
                  + " /run/idr-mesh-addresses/addresses.json",
                  timeout=30,
              )
              addresses_after = json.loads(client.succeed("cat /run/idr-mesh-addresses/addresses.json"))["state"]
              assert addresses_after["publicAddresses"] == addresses_before["publicAddresses"]
              assert new_source in addresses_after["localAddresses"]
              assert old_source not in addresses_after["localAddresses"]
              assert registration_revision() == revision_before

          client.succeed(
              f"ip address add {old_source}/24 dev eth1",
              f"ip route add {destination}/32 dev eth1 src {new_source} table 101",
              "nft add table inet mesh_test_source",
              "nft 'add chain inet mesh_test_source output { type filter hook output priority -10; policy accept; }'",
          )
          client.wait_until_succeeds(
              "jq -e " + shlex.quote(f'.state.localAddresses | index("{old_source}") != null')
              + " /run/idr-mesh-addresses/addresses.json",
              timeout=30,
          )

          def change_routing(command, source, previous_source):
              wait_mesh_idle(client)
              addresses_before = json.loads(client.succeed("cat /run/idr-mesh-addresses/addresses.json"))["state"]
              assert all(address in addresses_before["localAddresses"] for address in [source, previous_source])
              changed = time.monotonic()
              client.succeed(
                  "nft flush chain inet mesh_test_source output",
                  f"nft add rule inet mesh_test_source output ip saddr {previous_source} ip daddr {destination} udp dport 30000-32767 drop",
                  command,
                  f"ping -c 1 -W 3 -I {source} {destination}",
              )
              server.succeed(f"ping -c 1 -W 3 {instances[client_name]['address']}")
              client.wait_until_succeeds(request(server_name), timeout=60)
              assert time.monotonic() - changed < 60
              endpoint = server.succeed("ip netns exec idr-mesh-app wg show idr-mesh endpoints").split()[1]
              assert endpoint.rsplit(":", 1)[0] == source
              addresses_after = json.loads(client.succeed("cat /run/idr-mesh-addresses/addresses.json"))["state"]
              for field in ["publicAddresses", "localAddresses"]:
                  assert addresses_after[field] == addresses_before[field]
              assert registration_revision() == revision_before

          with subtest("refresh UDP sessions after a preferred source changes while both addresses remain assigned"):
              change_routing(
                  f"ip route replace {destination}/32 dev eth1 src {old_source} table 100",
                  old_source,
                  new_source,
              )

          with subtest("refresh UDP sessions after a policy rule selects another existing route"):
              change_routing("ip rule add priority 90 ipproto udp lookup 101", new_source, old_source)

          with subtest("ignore local-table routes"):
              wait_mesh_idle(client)
              addresses_before = client.succeed("cat /run/idr-mesh-addresses/addresses.json")
              for operation in ["add", "del"]:
                  collector_before = collections(client)
                  client.succeed(f"ip -6 route {operation} local fd00:ffff:fffe::1/128 dev lo table local")
                  retry(lambda _: collections(client) != collector_before, timeout_seconds=30)
                  wait_mesh_idle(client)
                  assert client.succeed("cat /run/idr-mesh-addresses/addresses.json") == addresses_before
                  assert registration_revision() == revision_before
              for name, machine in members.items():
                  assert machine.succeed(request(instances[name]["peer"])).strip() == instances[name]["peer"]
                  assert machine.succeed(
                      "systemctl show app.service --property=MainPID --value"
                  ) == pids[name]
        '';
    });
  };
}
