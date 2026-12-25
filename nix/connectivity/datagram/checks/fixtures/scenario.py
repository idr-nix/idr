import json
import time


def paths(node):
    return json.loads(node.wait_until_succeeds("idr-connectivity status", timeout=60))["paths"]


def wait_paths(punched, clients, timeout):
    """The public machine and the clients all share a port, or all use the service's own."""
    expected = [(public, len(clients))] + [(client, 1) for client in clients]
    retry(
        lambda _: all(
            [(path["transport"] == "punched", path["available"]) for path in paths(node)] == [(punched, True)] * count
            for node, count in expected
        ),
        timeout_seconds=timeout,
    )


def join(client, address):
    """Run WireGuard to the stable address of the public machine."""
    [path] = paths(client)
    key = client.succeed("umask 077; wg genkey | tee /run/wg.key | wg pubkey").strip()
    public.succeed(f"wg set wg0 peer {key} allowed-ips {address}/32")
    client.succeed(
        "ip link add wg0 mtu 1420 type wireguard",
        f"wg set wg0 private-key /run/wg.key peer {public_key} allowed-ips 10.99.0.1/32 endpoint {path['endpoint']}:30001",
        f"ip address add {address}/24 dev wg0",
        "ip link set wg0 up",
    )
    client.wait_until_succeeds("ping -c 1 -W 1 10.99.0.1", timeout=20)


def keep_sending(client):
    client.succeed("setsid ping -O -i 0.5 10.99.0.1 >/run/traffic.log 2>&1 </dev/null &")


def unanswered(client):
    return int(client.succeed("grep -c 'no answer yet' /run/traffic.log || true"))


def addresses(clients):
    """The stable addresses that WireGuard uses at both ends."""
    return [
        sorted(line.split()[1].rsplit(":", 1)[0] for line in node.succeed("wg show wg0 endpoints").splitlines())
        for node in [public, *clients]
    ]


def full_size(client, transport):
    """The largest packets take this kind of path whole, with no other overhead."""
    # After returning to a direct path the larger MTU is applied last.
    retry(lambda _: not json.loads(client.succeed("idr-connectivity status"))["networkPending"], timeout_seconds=15)
    machine.succeed("nft reset counters table inet wire")
    size = 1392 if transport == "direct" else 1388
    client.succeed(f"ping -c 5 -i 0.2 -M do -s {size} 10.99.0.1 | grep ' 0% packet loss'")
    machine.succeed(f"nft list counter inet wire {transport} | grep 'packets 5 '")


for node in [machine, public, first]:
    node.start()
machine.wait_for_unit("multi-user.target")

with subtest("a client behind a NAT uses the ports of a public machine directly"):
    wait_paths(False, [first], 60)
    public.succeed("ip route get 203.0.113.2 | grep -F 'src 203.0.113.1 '")
    first.succeed("grep -F '\"physical\":\"203.0.113.11\"' /run/idr-connectivity/paths.json")
    public_key = public.succeed("umask 077; wg genkey | tee /run/wg.key | wg pubkey").strip()
    public.succeed(
        "ip link add wg0 mtu 1420 type wireguard",
        "wg set wg0 listen-port 30001 private-key /run/wg.key",
        "ip address add 10.99.0.1/24 dev wg0",
        "ip link set wg0 up",
    )
    join(first, "10.99.0.2")
    full_size(first, "direct")

with subtest("a fresh flow in the reverse direction uses the verified source"):
    public.succeed("conntrack -D -p udp --dport 30001", "ping -c 1 -W 1 10.99.0.2")
    keep_sending(first)

with subtest("changing the reserved range releases the old route and moves the live peer"):
    initial = addresses([first])
    assert all(row[0].startswith("10.250.") for row in initial)
    # A packet translated under the old rules can move WireGuard back.
    public.succeed("systemd-run --unit=reverse ping -q -i 0.01 10.99.0.2")
    public.wait_until_succeeds("ping -c 1 -W 1 10.99.0.2", timeout=10)
    for node in [public, first]:
        node.succeed("/run/booted-system/specialisation/moved/bin/switch-to-configuration test")
        node.wait_until_succeeds("wg show wg0 endpoints | grep -F '10.249.'", timeout=25)
        node.wait_until_fails("ip -4 route show dev idr-connect | grep -F '10.250.0.0/16'", timeout=10)
        first.wait_until_succeeds("ping -c 1 -W 1 10.99.0.1", timeout=15)
    public.succeed("systemctl stop reverse")
    alone = addresses([first])
    assert alone == [[row[0].replace("10.250.", "10.249.")] for row in initial]
    full_size(first, "direct")

with subtest("a registration lost and restored does not leave the client on shared UDP"):
    key = first.succeed("wg show wg0 public-key").strip()
    public.succeed(f"wg set wg0 peer {key} remove")
    wait_paths(True, [first], 60)
    public.succeed(f"wg set wg0 peer {key} allowed-ips 10.99.0.2/32")
    first.wait_until_succeeds("ping -c 1 -W 1 10.99.0.1", timeout=15)
    full_size(first, "punched")
    # Boot during the retry interval, but keep the second caller off the LAN.
    second.start()
    second.block()
    wait_paths(False, [first], 135)
    full_size(first, "direct")
    assert addresses([first]) == alone

with subtest("a second client behind the NAT moves both to a shared port"):
    before = unanswered(first)
    second.unblock()
    wait_paths(True, [first, second], 120)
    join(second, "10.99.0.3")
    keep_sending(second)
    for client in [first, second]:
        full_size(client, "punched")
    # Two requests a second.
    assert unanswered(first) - before <= 10, first.succeed("cat /run/traffic.log")
    together = addresses([first, second])
    assert together[1] == alone[1] and set(alone[0]) < set(together[0]), (alone, together)

# The clients keep sending while the other tests run.
public.succeed("systemctl stop idr-connectivity.service")
stopped = time.monotonic()

nodes = {"alpha": 1, "beta": 2, "gamma": 3}


def inside(node, command):
    return f"ip netns exec {node} {command}"


def spawn(node, command, log):
    machine.succeed(f"setsid ip netns exec {node} {command} >/run/{log} 2>&1 </dev/null &")


def forward(node):
    peers = " ".join(f"192.0.2.{n} {n}" for name, n in nodes.items() if name != node)
    return f"datagram-forward 192.0.2.{nodes[node]} {nodes[node]} {peers}"


def statistics(node):
    names = ["queued", "bytes", "oldest", "dropped", "ignored", "rejected", "undelivered"]
    line = machine.succeed(f"tail -n 2 /run/{node}.log | head -n 1")
    return dict(zip(names, map(float, line.split())))


def configure(node):
    n = nodes[node]
    machine.succeed(
        f"ip -n {node} link set idr-connect mtu 1400 up",
        f"ip -n {node} address replace 10.250.0.{n}/24 dev idr-connect",
        f"ip -n {node} address replace fd50::{n}/64 dev idr-connect nodad",
    )


def transfer(minimum):
    result = machine.succeed(inside("alpha", "iperf3 --client 10.99.0.2 --time 3 --json"))
    speed = json.loads(result)["end"]["sum_received"]["bits_per_second"] / 1e6
    print(f"{speed:.0f} Mbit/s through WireGuard")
    assert speed > minimum, speed


machine.succeed("ip link add uplink type bridge", "ip link set uplink up")
for node, n in nodes.items():
    machine.succeed(
        f"ip netns add {node}",
        f"ip -n {node} link set lo up",
        f"ip link add port{n} master uplink type veth peer name eth0 netns {node}",
        f"ip link set port{n} up",
        f"ip -n {node} link set eth0 up",
        f"ip -n {node} address add 192.0.2.{n}/24 dev eth0",
    )

with subtest("a missing device is an error and is not created"):
    output = machine.fail(inside("alpha", f"timeout 5 {forward('alpha')} 2>&1"))
    assert "There is no persistent TUN device idr-connect" in output, output
    machine.fail("ip -n alpha link show idr-connect")

for node in nodes:
    machine.succeed(f"ip -n {node} tuntap add dev idr-connect mode tun")
    configure(node)
    spawn(node, forward(node), f"{node}.log")
    spawn(node, "datagram-traffic echo", f"{node}-echo.log")
machine.wait_until_succeeds("test $(cat /run/{alpha,beta,gamma}.log | wc -l) -ge 6")

with subtest("datagrams of every size arrive intact over IPv4 and IPv6"):
    machine.succeed(inside("alpha", "datagram-traffic sizes 2"))

with subtest("other packets are ignored and counted"):
    before = statistics("alpha")["ignored"]
    machine.succeed(inside("alpha", "datagram-traffic crafted 1 2"))
    machine.succeed("sleep 0.3")
    assert statistics("alpha")["ignored"] >= before + 6
    assert statistics("alpha")["rejected"] == 3

with subtest("kernel WireGuard runs over the device and changes the family"):
    for node in ["alpha", "beta"]:
        machine.succeed(f"umask 077; wg genkey > /run/{node}.key; wg pubkey < /run/{node}.key > /run/{node}.pub")
    for node, peer in [("alpha", "beta"), ("beta", "alpha")]:
        machine.succeed(
            f"ip -n {node} link add wg0 mtu 1320 type wireguard",
            inside(node, f"wg set wg0 listen-port 30001 private-key /run/{node}.key peer $(cat /run/{peer}.pub) "
                         f"allowed-ips 10.99.0.{nodes[peer]}/32 endpoint 10.250.0.{nodes[peer]}:30001"),
            f"ip -n {node} address add 10.99.0.{nodes[node]}/24 dev wg0",
            f"ip -n {node} link set wg0 up",
        )
    spawn("beta", "iperf3 --server", "iperf3.log")
    machine.wait_until_succeeds(inside("beta", "ss -Hltn 'sport = :5201' | grep -q ."))
    transfer(20)
    machine.succeed(inside("alpha", "wg set wg0 peer $(cat /run/beta.pub) endpoint [fd50::2]:30001"))
    transfer(20)
    machine.succeed(inside("beta", "wg show wg0 endpoints | grep -F '[fd50::1]:30001'"))

with subtest("long transfers delay neither another flow nor another peer"):
    machine.succeed("tc -n alpha qdisc add dev eth0 root tbf rate 20mbit burst 16k limit 256k")
    spawn("alpha", "datagram-traffic flood 2 5001 60 8", "flood.log")
    time.sleep(2)
    for peer in [2, 3]:
        worst = float(machine.succeed(inside("alpha", f"datagram-traffic quiet {peer} 2")))
        print(f"largest round trip to {peer}: {worst * 1000:.0f} ms")
        # The bulk flow alone waits much longer than this.
        assert worst < 0.2, worst
        full = statistics("alpha")
        print(full)
        assert full["oldest"] > 0.3 and full["dropped"] > 0 and 0 < full["bytes"] <= 4 * 1024 * 1024, full
    machine.wait_until_fails("pgrep -f '[t]raffic flood'")
    machine.succeed("tc -n alpha qdisc del dev eth0 root", "sleep 1")
    drained = statistics("alpha")
    assert (drained["queued"], drained["bytes"], drained["oldest"]) == (0, 0, 0), drained

with subtest("a link that goes down and returns does not end the tunnel"):
    machine.succeed("ip -n beta link set idr-connect down")
    machine.fail(inside("alpha", "timeout 2 datagram-traffic quiet 2 1"))
    machine.succeed("sleep 0.3")
    assert statistics("beta")["undelivered"] > 0
    configure("beta")
    machine.succeed(inside("alpha", "datagram-traffic quiet 2 1"))

with subtest("the loss of the device ends the tunnel"):
    machine.succeed("pgrep -f '[f]orward 192.0.2.3 '", "ip -n gamma link delete idr-connect")
    machine.wait_until_fails("pgrep -f '[f]orward 192.0.2.3 '", timeout=10)
    machine.succeed("grep -F 'TUN device' /run/gamma.log")

with subtest("both clients return after a long outage of the public machine"):
    time.sleep(max(0, 80 - (time.monotonic() - stopped)))
    for client in [first, second]:
        client.fail("ping -c 1 -W 1 10.99.0.1")
        assert not any(path["available"] for path in paths(client))
    public.succeed("systemctl start idr-connectivity.service")
    started = time.monotonic()
    for client in [first, second]:
        client.wait_until_succeeds("ping -c 1 -W 1 10.99.0.1", timeout=45)
    wait_paths(True, [first, second], 45)
    print(f"recovered in {time.monotonic() - started:.0f} s")
    for client in [first, second]:
        full_size(client, "punched")
    assert addresses([first, second]) == together

with subtest("a replacement client takes over a reused NAT mapping"):
    # Keep the public machine's old peer. A new installation can get
    # the same exterior UDP port before the old registration expires.
    second.succeed(
        "ip link set wg0 down",
        "systemctl stop idr-connectivity-links.service",
        "rm /var/lib/private/idr-connectivity/{identity,routes}.json",
        "systemctl start idr-connectivity.service",
    )

    def replaced(_):
        known = paths(public)
        return len(known) == 3 and sum(p["available"] for p in known) == 2

    retry(replaced, timeout_seconds=45)
    records = json.loads(public.succeed("cat /run/idr-connectivity/paths.json"))["paths"]
    assert len(records) == 3 and len({(p["physical"], p["port"]) for p in records}) == 2, records
    second.succeed("ip link set wg0 up")
    second.wait_until_succeeds("ping -c 1 -W 1 10.99.0.1", timeout=15)
    first.succeed("ping -c 1 -W 1 10.99.0.1")
    renewed = addresses([first, second])
    assert len(set(renewed[0]) - set(together[0])) == 1 and renewed[1:] == together[1:], renewed
