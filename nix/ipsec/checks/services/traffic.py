import json
import re
import shlex


def mesh_address(machine, unit):
    namespace = f"/run/idr-mesh-netns/{unit}/namespace"
    return machine.succeed(
        f"nsenter --net={namespace} ip -6 -o addr show dev idr-mesh scope global | awk '{{print $4}}' | cut -d/ -f1"
    ).strip()


def command(machine, namespace, line):
    machine.succeed(namespace + " sh -c " + shlex.quote(f"echo '{line}' | nc -u -w1 127.0.0.1 5600"))


def voice_command(line):
    command(alpha, "nsenter --net=/run/idr-mesh-netns/voice/namespace", line)


def phone_command(line):
    command(customer, "ip netns exec handset", line)


def turn_logs():
    return customer.succeed("journalctl -u turn-client -o cat --no-pager")


def received():
    counters = re.findall(r"tot_recv_msgs=(\d+)", turn_logs())
    return int(counters[-1]) if counters else 0


def wait_echoes():
    before = received()
    retry(lambda _: received() >= before + 10, timeout_seconds=25)

def relay_addresses():
    return re.findall(r"Received relay addr: (\S+)", turn_logs())


def rtp(machine, source, destination):
    # tcpdump decodes the directly attached IP headers on both legs, before
    # WireGuard and ESP. Pick the negotiated G.711 payloads and omit RTCP.
    return (
        "tcpdump -tt -nn -T rtp -r /tmp/call.pcap "
        f"'udp and src host {source} and dst host {destination} and portrange 40000-40999' "
        "2>/dev/null | grep -E 'udp/rtp [0-9]+ c(0|8)([ *]|$)'"
    )


def wait_media(legs):
    # Require new packets after each transition on every observed flow.
    for machine, source, destination in legs:
        count = rtp(machine, source, destination) + " | wc -l"
        before = int(machine.succeed(count))
        machine.wait_until_succeeds(f"test $({count}) -gt {before + 5}", timeout=25)


def capture_media(unit, customer_interface):
    for machine, capture in [
        (customer, f"tcpdump -i {customer_interface}"),
        (alpha, "nsenter --net=/run/idr-mesh-netns/voice/namespace tcpdump -i idr-mesh"),
    ]:
        machine.succeed(f"{run} --unit={unit} {capture} --immediate-mode -U -s 0 -w /tmp/call.pcap udp")
        machine.wait_until_succeeds(f"journalctl -u {unit} | grep -q 'listening on'")


def dialog_messages(source):
    output = customer.succeed(
        f"tcpdump -tt -nn -A -r /tmp/call.pcap 'udp and src host {source} and port 5080' 2>/dev/null"
    )
    # tcpdump prints the IP headers on a line starting with its timestamp.
    return re.split(r"(?m)^\d+\.\d+ IP ", output)[1:]


def confirmed_invites(call_id):
    accepted = set()
    for message in dialog_messages(phone_ip):
        if "SIP/2.0 200 " in message and f"Call-ID: {call_id}" in message:
            seq = re.search(r"(?im)^CSeq:\s*(\d+)\s+INVITE", message)
            if seq:
                accepted.add(seq[1])
    # The handset's 200 can arrive before the application sees it. The
    # next offer must wait for the ACK through the replacement gateway.
    acknowledged = set()
    for message in dialog_messages(sip_ip):
        if f"Call-ID: {call_id}" in message:
            seq = re.search(r"(?im)^CSeq:\s*(\d+)\s+ACK", message)
            if seq:
                acknowledged.add(seq[1])
    return accepted & acknowledged


# Bring up the standby after beta owns all three services. Cutting power to
# beta later will then exercise both the SIP and TURN service transitions.
for machine in [alpha, beta, customer, east, west]:
    machine.start()
alpha.wait_for_unit("idr-etcd-rbac-main.service")
customer.wait_for_unit("strongswan-swanctl")
customer.succeed("systemctl start handset handset2")
run = "systemd-run --setenv=PATH=/run/current-system/sw/bin"
customer.succeed(f"{run} --unit=private-peer ip netns exec handset turnutils_peer -L {phone_ip} -p 3480")
customer.wait_until_succeeds("swanctl --list-sas --child customer | grep -q INSTALLED", timeout=120)
alpha.succeed("systemctl start calls.service voice.service media.service")
for machine, unit in [(alpha, "voice"), (alpha, "media"), (alpha, "calls")]:
    wait_registered(machine, unit)
sip_healthy = (
    "systemctl is-active --quiet sip.service && "
    f"grep -q '^idr_sip_instances_healthy{{gateway=\"sip\",application=\"{voice_id}\"}} 1' /run/idr-sip-sip/metrics.prom"
)
beta.wait_until_succeeds(sip_healthy, timeout=120)
for unit in ["turnin", "turnout"]:
    beta.wait_until_succeeds(f"jq -e 'any(.content.generations[]; .state == \"current\")' /run/idr-coturn-{unit}/status.json")
turn_client = "turnutils_uclient -v -c --no-even-port -u alice -W public-test-turn"

with subtest("a mesh client obtains a private IPv4 allocation and exchanges data with the customer"):
    turn_host = mesh_address(beta, "turnout")
    reply = alpha.succeed(
        inside(f"{turn_client} -X -e {phone_ip} -r 3480 -n 20 -z 20 {turn_host}", "media") + " 2>&1",
        timeout=30,
    )
    relay = re.search(rf"IPv4\. Received relay addr: {re.escape(turn_out_ip)}:(\d+)", reply)
    assert relay and 22000 <= int(relay[1]) <= 22199, reply
    assert "Total lost packets 0 (0.000000%)" in reply, reply

with subtest("an IPv4 customer allocates an IPv6 TURN relay to reach a mesh media server"):
    media = mesh_address(alpha, "media")
    turn_mesh = mesh_address(beta, "turnin")
    customer.succeed(
        f"{run} --unit=turn-client ip netns exec handset stdbuf -oL {turn_client} -x -L {phone_ip} "
        f"-e {media} -r 3480 -n 12000 -z 20 {turn_in_ip}"
    )
    wait_echoes()
    allocations = relay_addresses()
    assert allocations and all(addr.startswith(f"{turn_mesh}:") for addr in allocations), allocations

voice_ip = mesh_address(alpha, "voice")
sip_mesh_ip = mesh_address(beta, "sip")

with subtest("one SIP workload uses different VPNs for two private carriers"):
    customer.wait_until_succeeds("swanctl --list-sas --child customer2 | grep -q INSTALLED", timeout=55)
    namespace = "nsenter --net=/run/idr-mesh-netns/sip/namespace"
    routes = [
        json.loads(beta.wait_until_succeeds(
            f"{namespace} ip -j route get {phone} | jq -e '.[] | select(.dev | startswith(\"idri\"))'",
            timeout=30,
        ))
        for phone in [phone_ip, second_phone_ip]
    ]
    assert routes[0]["dev"] != routes[1]["dev"], routes
    assert all(route["prefsrc"] == sip_ip for route in routes), routes
    capture_media("second-capture", "handset2-lan")
    voice_command("/dial sip:+4930444@provider2.test")
    customer.wait_until_succeeds("journalctl -u handset2 | grep -q 'Call established'", timeout=30)
    wait_media([
        (alpha, voice_ip, sip_mesh_ip),
        (alpha, sip_mesh_ip, voice_ip),
        (customer, second_phone_ip, sip_ip),
        (customer, sip_ip, second_phone_ip),
    ])
    voice_command("/hangup")
    customer.wait_until_succeeds("journalctl -u handset2 | grep -q terminated", timeout=15)
    alpha.wait_until_succeeds("journalctl -u voice | grep -q terminated", timeout=15)
    for machine in (alpha, customer):
        machine.succeed("systemctl stop second-capture")

zulu.start()
zulu.wait_for_unit("multi-user.target")
zulu.wait_for_unit("idr-mesh-firewall@sip.service")
legs = [
    (alpha, voice_ip, sip_mesh_ip),
    (alpha, sip_mesh_ip, voice_ip),
    (customer, phone_ip, sip_ip),
    (customer, sip_ip, phone_ip),
]
capture_media("capture", "handset-lan")

with subtest("a private IPv4 trunk calls the IPv6 mesh application and gets a routable address in its SDP and SIP route"):
    phone_command(f"/dial sip:+4930111@{sip_ip}")
    for machine, unit, count in [(alpha, "voice", 2), (customer, "handset", 1)]:
        machine.wait_until_succeeds(f"test $(journalctl -u {unit} | grep -c 'Call established') -ge {count}", timeout=45)
    wait_media(legs)
    answer = next(m for m in dialog_messages(sip_ip) if "SIP/2.0 200 " in m and f"c=IN IP4 {sip_ip}" in m)
    assert any(sip_ip in line for line in answer.splitlines() if line.lower().startswith("record-route:")), answer
    call_id = next(line.split(":", 1)[1].strip() for line in answer.splitlines() if line.lower().startswith("call-id:"))

with subtest("rekeying a real CHILD_SA preserves the SIP dialog and TURN allocation"):
    customer.succeed("swanctl --rekey --child customer")
    wait_media(legs)
    wait_echoes()

with subtest("the standby gateway carries both media sessions after the active gateway loses power"):
    ready = "test -e /run/idr-ipsec/gateway/ready"
    owners = [m for m in [east, west] if m.execute(ready)[0] == 0]
    assert len(owners) == 1
    standby = west if owners[0] == east else east
    def tunnel_index():
        route = json.loads(beta.succeed(f"ip -n idr-mesh-turnin -j route get {phone_ip}"))[0]
        return json.loads(beta.succeed(f"ip -n idr-mesh-turnin -j link show dev {route['dev']}"))[0]["ifindex"]

    previous_tunnel = tunnel_index()
    owners[0].crash()
    standby.wait_until_succeeds(ready, timeout=50)
    wait_media(legs)
    wait_echoes()
    assert relay_addresses() == allocations
    assert tunnel_index() == previous_tunnel
    customer.succeed("systemctl stop turn-client")

with subtest("the second SIP machine restores the established call on both negotiated addresses and ports"):
    beta.crash()
    zulu.wait_until_succeeds(sip_healthy, timeout=55)
    assert mesh_address(zulu, "sip") == sip_mesh_ip
    wait_media(legs)
    # Check both media paths before either phone asks to renegotiate SDP.
    for machine, source, destination in legs:
        samples = machine.succeed(rtp(machine, source, destination)).splitlines()
        endpoints = set()
        for line in samples:
            match = re.search(r" (\S+) > (\S+): ", line)
            assert match, line
            endpoints.add(match.groups())
        assert len(endpoints) == 1, endpoints
        times = [float(line.split()[0]) for line in samples]
        longest_gap = max(end - start for start, end in zip(times, times[1:]))
        print(f"{source} to {destination}: longest gap in RTP was {longest_gap:.3f}s")
        assert longest_gap < 60, longest_gap
    # Two fresh CSeqs with the original customer-visible Call-ID exercise
    # in-dialog routing and negotiation on the replacement SIP machine.
    for action in ["/hold", "/resume"]:
        before = confirmed_invites(call_id)
        voice_command(action)
        retry(lambda _: bool(confirmed_invites(call_id) - before), timeout_seconds=20)
    wait_media(legs)
    phone_command("/hangup")
    alpha.wait_until_succeeds("test $(journalctl -u voice | grep -c terminated) -ge 2", timeout=15)
    for machine in [alpha, customer]:
        machine.succeed("systemctl stop capture")

with subtest("the client allocates again on the replacement TURN machine using the same private address"):
    zulu.wait_until_succeeds("jq -e 'any(.content.generations[]; .state == \"current\")' /run/idr-coturn-turnin/status.json")
    reply = customer.succeed(
        f"ip netns exec handset {turn_client} -x -L {phone_ip} -e {media} -r 3480 -n 20 -z 20 {turn_in_ip} 2>&1",
        timeout=30,
    )
    assert f"IPv6. Received relay addr: {turn_mesh}:" in reply, reply
    assert "Total lost packets 0 (0.000000%)" in reply, reply

with subtest("the mesh application starts a new outbound call through both replacements"):
    voice_command("/dial sip:+4930222@provider.test")
    for machine, unit, count in [(alpha, "voice", 3), (customer, "handset", 2)]:
        machine.wait_until_succeeds(f"test $(journalctl -u {unit} | grep -c 'Call established') -ge {count}", timeout=30)
    voice_command("/hangup")
    customer.wait_until_succeeds("test $(journalctl -u handset | grep -c terminated) -ge 2", timeout=15)
