import ipaddress
import shlex
from datetime import timedelta


def route_command(command, workload):
    if workload is None:
        return command
    return f"ip netns exec idr-mesh-{workload} {command}"


def exchange(destination, transport="tcp", port=permitted, source=None, source_port=None, size=48):
    command = f"{traffic} exchange {transport} {destination} {port} --size {size}"
    if source is not None:
        command += f" --source {source}"
    if source_port is not None:
        command += f" --source-port {source_port}"
    return command


def expect_sender(machine, command, address, workload=None):
    output = machine.wait_until_succeeds(route_command(command, workload), timeout=45)
    assert ipaddress.ip_address(output.strip()) == ipaddress.ip_address(address), output


def tunnel_metrics(name):
    data = beta.wait_until_succeeds(f"cat {metric_files[name]}", timeout=15)
    assert old_psk not in data
    for site in sites.values():
        assert all(site[field] not in data for field in ("customerIdIke", "gatewayIdIke", "customerOuter", "gatewayOuter"))
    fields = (line.split() for line in data.splitlines() if line.startswith("idr_ipsec_"))
    values = {key: float(value) for key, value in fields}
    assert values["idr_ipsec_tunnel_expected"] == (name == "site6")
    return values


def initiate_site4():
    customer.wait_until_succeeds("swanctl --initiate --timeout 8 --child site4", timeout=90)
    beta.wait_until_succeeds("test -f /run/idr-ipsec/site4/ready")
    retry(lambda _: tunnel_metrics("site4")["idr_ipsec_tunnel_up"] == 1, timeout=timedelta(seconds=15))


def capture(machine, unit, interface, workload=None):
    path = f"/run/{unit}.pcap"
    command = route_command(f"{tcpdump} -Z root -U -Q out -s 128 -i {interface} -w {path}", workload)
    if machine == beta and workload is None:
        command = "ip netns exec physical " + command
    machine.succeed(f"systemd-run --unit={unit} -p KillSignal=SIGINT {command}")
    machine.wait_until_succeeds(f"journalctl -b -u {unit} -o cat | grep -F 'listening on'", timeout=20)
    return path


setup_mesh()
customer.wait_for_unit("strongswan-swanctl.service")
customer.wait_for_unit("ipsec-test-traffic.service")
with subtest("the gateway retries after the customer refuses the connection"):
    customer.succeed("echo 'connections {}' >/run/empty.conf", "swanctl --load-conns --file /run/empty.conf")
    beta.succeed("systemctl start " + " ".join(f"{name}.service" for name in sites))
    beta.wait_until_succeeds("journalctl -b -u idr-ipsec-charon -o cat | grep -F 'received NO_PROPOSAL_CHOSEN'", timeout=30)
    retry(lambda _: tunnel_metrics("site6")["idr_ipsec_initiations_total"] > 0, timeout=timedelta(seconds=15))
    assert tunnel_metrics("site6")["idr_ipsec_tunnel_up"] == 0
    customer.succeed("swanctl --load-conns")
    beta.wait_until_succeeds("test -f /run/idr-ipsec/site6/ready", timeout=30)
    assert beta.succeed("systemctl show idr-ipsec-vpn-site6 -p NRestarts --value").strip() == "0"
    print(beta.succeed("systemd-analyze security --no-pager idr-ipsec-vpn-site6.service").splitlines()[-1])

alpha.succeed("systemctl start " + " ".join(f"{site['work']}.service" for site in sites.values()))
for name, site in sites.items():
    for machine, unit in [(beta, name), (alpha, site["work"])]:
        try:
            wait_registered(machine, unit)
        except Exception:
            print(machine.succeed("journalctl -b -n 75 -o cat -u idr-mesh-agent -u idr-mesh-netd"))
            raise
    customer.wait_until_succeeds(f"swanctl --list-conns --ike {name} | grep -F 'IKEv2'")

outside = capture(beta, "outside", "eth1")
fallback = capture(alpha, "fallback", "idr-publish", "work4")

with subtest("native IPv4 and IPv6 traffic in both directions over each authenticated site"):
    initiate_site4()
    for site in sites.values():
        for work_ip, remote_ip in zip(site["workload"], site["customer"], strict=True):
            for proto, size in [("tcp", 131072), ("udp", 1180)]:
                # Ordinary workloads leave source address selection to Linux.
                expect_sender(alpha, exchange(remote_ip, proto, size=size), work_ip, site["work"])
                expect_sender(customer, exchange(work_ip, proto, source=remote_ip, size=size), remote_ip)

with subtest("an attachment without port filtering carries ICMP"):
    site = sites["site6"]
    local, remote = site["workload"][0], site["customer"][0]
    for destination in site["customer"]:
        alpha.succeed(route_command(f"ping -c 1 -W 3 {destination}", "work6"))
    customer.succeed(f"ping -I {remote} -c 1 -W 3 {local}")

with subtest("an IPv6 workload learns the MTU of the protected path"):
    site = sites["site6"]
    beta.succeed("ip -n idr-mesh-site6 link set dev ipsec0 mtu 1280")
    destination = site["customer"][1]
    probe = exchange(destination, "udp", size=1300) + " --pmtu"
    reported = alpha.succeed(route_command(probe, site["work"]))
    assert int(reported.strip()) == 1280, reported
    expect_sender(alpha, exchange(destination, "udp", size=1200), site["workload"][1], site["work"])

with subtest("both directions enforce the declared port and workload identity"):
    site = sites["site4"]
    work_ip, remote_ip = site["workload"][0], site["customer"][0]
    # The server on each side really is listening on the forbidden port.
    expect_sender(alpha, exchange(work_ip, port=restricted, source=work_ip), work_ip, site["work"])
    expect_sender(customer, exchange(remote_ip, port=restricted, source=remote_ip), remote_ip)
    for proto in ["tcp", "udp"]:
        alpha.fail(route_command(exchange(remote_ip, proto, port=restricted), site["work"]))
        customer.fail(exchange(work_ip, proto, port=restricted, source=remote_ip))
    # The remote port is chosen by the customer in a media negotiation.
    expect_sender(alpha, exchange(remote_ip, "udp", port=restricted, source=work_ip, source_port=media_port), work_ip, site["work"])
    alpha.fail(route_command(exchange(remote_ip, "udp", port=restricted, source=work_ip, source_port=media_port + 1), site["work"]))
    alpha.fail(route_command(exchange(remote_ip), "app"))
    # The workload of site6 also reaches this site through a second
    # attachment. The address of its first attachment cannot leave here.
    expect_sender(alpha, exchange(remote_ip), second_site_addresses[0], "work6")
    alpha.fail(route_command(exchange(remote_ip, source=sites["site6"]["workload"][0]), "work6"))
    alpha.fail(route_command(f"ping -c 1 -W 1 {remote_ip}", "work6"))
    # The wrong inner source still falls within IKE's broad local selector.
    # No datagram may reach the customer, even if replies cannot return.
    wrong = "10.44.0.99"
    alpha.succeed(f"ip -n idr-mesh-work4 address add {wrong}/32 dev lo")
    alpha.fail(route_command(exchange(remote_ip, "udp", source=wrong), "work4"))
    customer.fail(f"journalctl -b -u ipsec-test-traffic -o cat | grep -Fx {wrong}")

with subtest("a fresh CHILD_SA carries traffic after rekeying"):
    beta.wait_until_succeeds("grep -qx 'idr_ipsec_tunnel_up 1' /run/idr-telemetry/files/site4/ipsec.prom", timeout=20)
    counters = [f"idr_ipsec_{direction}_{unit}_total" for direction in ("received", "sent") for unit in ("bytes", "packets")]
    for name, site in sites.items():
        def inbound_spi():
            output = customer.succeed(f"swanctl --list-sas --ike {name}")
            return [line.split()[1] for line in output.splitlines() if line.split()[:1] == ["in"]]

        before = inbound_spi()
        assert len(before) == 1, before
        baseline = tunnel_metrics(name)
        assert baseline["idr_ipsec_tunnel_up"] == 1 and all(baseline[key] > 0 for key in counters)
        customer.succeed(f"swanctl --rekey --child {name}")
        retry(lambda _: bool(set(inbound_spi()) - set(before)), timeout_seconds=30)
        expect_sender(alpha, exchange(site["customer"][0]), site["workload"][0], site["work"])

        def advanced(_):
            current = tunnel_metrics(name)
            return current["idr_ipsec_tunnel_up"] == 1 and all(current[key] > baseline[key] for key in counters)

        retry(advanced, timeout=timedelta(seconds=20))

with subtest("loss of one tunnel leaves its protected networks unreachable through public egress"):
    site = sites["site4"]
    # The public path can reach the very same customer machine and port.
    expect_sender(alpha, exchange(site["customerOuter"]), "192.168.1.1", site["work"])
    customer.succeed("swanctl --terminate --ike site4 --timeout 10")
    beta.wait_until_fails("test -f /run/idr-ipsec/site4/ready")
    retry(lambda _: tunnel_metrics("site4")["idr_ipsec_tunnel_up"] == 0, timeout=timedelta(seconds=15))
    assert tunnel_metrics("site6")["idr_ipsec_tunnel_up"] == 1
    for remote_ip in site["customer"]:
        alpha.fail(route_command(exchange(remote_ip), "work4"))
    expect_sender(alpha, exchange(sites["site6"]["customer"][1]), sites["site6"]["workload"][1], "work6")

with subtest("the gateway reloads its PSK and requires the replacement for new IKE associations"):
    replacement = "public-ipsec-test-key-two"
    beta.succeed(
        f"printf %s {replacement} >/run/mesh-test-secrets/key4",
        "systemctl reload idr-ipsec-vpn-site4.service",
    )
    customer.fail("swanctl --initiate --timeout 8 --child site4")
    customer.succeed(
        f"sed -i 's/{old_psk}/{replacement}/' /run/ipsec-test/site4.conf",
        "swanctl --load-creds --clear --noprompt",
    )
    initiate_site4()
    expect_sender(alpha, exchange(sites["site4"]["customer"][0]), sites["site4"]["workload"][0], "work4")

with subtest("rotating the CA and certificate keeps the initiating tunnel up"):
    def association():
        lines = customer.succeed("swanctl --list-sas --ike site6").splitlines()
        assert lines and "ESTABLISHED" in lines[0], lines
        return lines[0]

    original = association()

    def reload_gateway(*changes):
        beta.succeed(*changes, "systemctl reload idr-ipsec-vpn-site6.service")
        expect_sender(alpha, exchange(sites["site6"]["customer"][1]), sites["site6"]["workload"][1], "work6")
        assert association() == original

    reload_gateway(f"cat {new_certs}/ca.pem >> /run/mesh-test-secrets/ca")
    reload_gateway(
        f"install -m 0400 {new_certs}/gateway.pem /run/mesh-test-secrets/certificate",
        f"install -m 0400 {new_certs}/gateway.key /run/mesh-test-secrets/privateKey",
    )
    # The customer now trusts only the new gateway but still uses its old leaf.
    load_customer = "swanctl --load-all --clear --noprompt --file /run/rotated/swanctl.conf"
    customer.succeed(
        "cp -rL /etc/swanctl /run/rotated",
        f"install -m 0400 {new_certs}/ca.pem /run/rotated/x509ca/site6.pem",
        load_customer,
    )
    reload_gateway(f"install -m 0400 {new_certs}/ca.pem /run/mesh-test-secrets/ca")

with subtest("only the site's current CA can authenticate its certificate peer"):
    customer.succeed("swanctl --terminate --ike site6 --timeout 10")
    beta.wait_until_fails("test -f /run/idr-ipsec/site6/ready")
    expect_sender(alpha, exchange(sites["site4"]["customer"][0]), second_site_addresses[0], "work6")
    alpha.fail(route_command(exchange(sites["site6"]["customer"][0]), "work6"))
    # The original authority may still be in the gateway's certificate cache.
    customer.fail("swanctl --initiate --timeout 8 --child site6")
    # Nor may a negotiation that waits for an absent customer keep the trust
    # it started with.
    customer.succeed("systemctl stop strongswan-swanctl.service")
    pending = "swanctl --uri unix:///run/idr-ipsec/charon.vici --list-sas --ike idr-site-site6 | grep -F CONNECTING"
    waiting = beta.wait_until_succeeds(pending, timeout=30).strip()
    beta.succeed("systemctl reload idr-ipsec-vpn-site6.service")
    beta.fail(f"{pending} | grep -F {shlex.quote(waiting)}")
    customer.succeed("systemctl start strongswan-swanctl.service")
    customer.succeed(
        f"install -m 0400 {new_certs}/customer.pem /run/rotated/x509/site6.pem",
        f"install -m 0400 {new_certs}/customer.key /run/rotated/private/site6.pem",
        load_customer,
    )
    beta.wait_until_succeeds("test -f /run/idr-ipsec/site6/ready", timeout=30)
    assert association() != original
    expect_sender(alpha, exchange(sites["site6"]["customer"][1]), sites["site6"]["workload"][1], "work6")

with subtest("only ESP and UDP-encapsulated ESP carry protected payloads on the physical link"):
    beta.succeed("systemctl stop outside.service")
    alpha.succeed("systemctl stop fallback.service")

    def packets(machine, path, expression):
        return machine.succeed(f"tcpdump -nn -r {path} -c 1 {shlex.quote(expression)} 2>/dev/null").strip()

    assert packets(beta, outside, "ip and udp dst port 4500 and udp[8:4] != 0 and greater 800")
    assert packets(beta, outside, "ip6 and ip6[6] == 50 and greater 800")
    for site in sites.values():
        networks = site["localSubnets"] + site["remoteSubnets"]
        assert not packets(beta, outside, " or ".join(f"net {subnet}" for subnet in networks))
    assert packets(alpha, fallback, "tcp and dst host 192.168.1.3 and dst port 11771")
    assert not packets(alpha, fallback, " or ".join(f"dst net {subnet}" for subnet in sites["site4"]["remoteSubnets"]))
