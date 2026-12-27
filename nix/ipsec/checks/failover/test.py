# The old owner can keep its kernel, daemon and active SA throughout a
# partition. Exercise the IKE fence with real packets from the customer.

active_target = "idr-mesh-active@gateway.target"
vpn_ready = "test -e /run/idr-ipsec/gateway/ready"
control_units = "idr-mesh-agent.service idr-mesh-netd.service idr-mesh-fence@gateway.service"


def round_trip():
    outbound = f"{echo_client} udp {customer_ip} 8080 --source {workload_ip}"
    inbound = f"{echo_client} tcp {workload_ip} 8080 --source {customer_ip}"
    assert alpha.wait_until_succeeds(inside(outbound, "client"), timeout=90).strip() == workload_ip
    assert customer.wait_until_succeeds(inbound, timeout=90).strip() == customer_ip


def owner(machine):
    machine.wait_until_succeeds(f"systemctl is-active {active_target}", timeout=120)
    machine.wait_until_succeeds(vpn_ready, timeout=90)
    endpoint = vip if floating else candidates[machine.name]
    # The ordinary customer's kernel has installed the negotiated ESP SA to
    # the expected public address. The echo tests verify its inner selectors.
    customer.wait_until_succeeds(f"ip xfrm state | grep -F 'dst {endpoint}'", timeout=90)
    round_trip()


def standby(machine):
    machine.wait_for_unit("idr-mesh-netns@gateway.service", timeout=90)
    machine.wait_until_fails(f"systemctl is-active {active_target}", timeout=45)
    machine.wait_until_fails(vpn_ready, timeout=45)
    machine.fail("systemctl is-active idr-ipsec-vpn-gateway.service")


def nft(machine, *commands):
    # The replicas' uplinks and the outer fence are in this namespace.
    machine.succeed(*[f"ip netns exec physical nft '{command}'" for command in commands])


def gate_permit(namespace, table):
    return f"ip netns exec {namespace} nft get element inet {table} permit '{{ ipv4 }}'"


outer_permit = gate_permit("physical", host_gate)
mesh_permit = gate_permit("idr-mesh-gateway", "idr_singleton")


def has_vip(machine):
    # A machine that has just booted may still be moving its uplink.
    return f"{vip}/32" in machine.wait_until_succeeds("ip -n physical -4 address show dev eth1", timeout=30)


def probe_ike():
    # A diagnostic datagram joins the kernel packet path for the old
    # endpoint. Its fixed source port isolates it from charon's IKE traffic.
    customer.succeed(
        "printf 'fence-probe' | "
        + f"{socat} -u STDIN UDP4-DATAGRAM:{candidates['beta']}:500,bind={customer_outer}:42000"
    )


def probe_count():
    data = json.loads(beta.succeed("ip netns exec physical nft -j list counter inet test_ike probe"))
    return next(obj["counter"]["packets"] for obj in data["nftables"] if "counter" in obj)


def release_reply():
    customer.succeed("touch /run/send-held-ipsec-reply")
    alpha.wait_until_succeeds("test -e /run/held-ipsec-socket-passed", timeout=10)


alpha.start()
customer.start()
beta.start()
alpha.wait_for_unit("idr-etcd-rbac-main.service")
alpha.wait_for_unit("client.service")
customer.wait_for_unit("strongswan-swanctl.service")
customer.wait_for_unit("customer-echo.service")

with subtest("the original gateway establishes the tunnel and the other machine stays on standby"):
    owner(beta)
    west.start()
    standby(west)
    west.wait_for_unit("idr-mesh-agent.service")
    if floating:
        assert has_vip(beta)
        assert not has_vip(west)
    else:
        # Rebuilding a passive candidate's namespace must reinstall its
        # default-closed firewall before it can campaign again.
        west.succeed("systemctl stop idr-mesh-netns@gateway.service")
        west.wait_until_fails("systemctl is-active idr-mesh-firewall@gateway.service")
        west.succeed("systemctl start idr-mesh-netns@gateway.service")
        west.wait_for_unit("idr-mesh-firewall@gateway.service")
        west.succeed("ip netns exec idr-mesh-gateway nft list set inet idr_singleton permit")
        west.fail(mesh_permit)

    round_trip()
    customer.succeed("systemctl start delayed-reply.service")
    customer.wait_until_succeeds("test -e /run/held-ipsec-server", timeout=15)
    alpha.succeed(f"systemd-run --unit=held-flow ip netns exec idr-mesh-client {held_flow}")
    alpha.wait_until_succeeds("test -e /run/held-ipsec-socket", timeout=20)

if floating:
    with subtest("a hard gateway power loss moves the public IP and preserves both private endpoint addresses"):
        beta.crash()
        owner(west)
        release_reply()
        assert has_vip(west)
        beta.start()
        standby(beta)
        assert not has_vip(beta)
else:
    with subtest("a partitioned, stalled owner loses the kernel permission to serve its customer"):
        # This counter runs after the single-owner fence and before the normal
        # host firewall. It records only probes which passed that fence.
        nft(
            beta,
            "add table inet test_ike",
            "add counter inet test_ike probe",
            "add chain inet test_ike input { type filter hook input priority -200; policy accept; }",
            "add rule inet test_ike input udp sport 42000 udp dport 500 counter name probe",
        )
        probe_ike()
        retry(lambda _: probe_count() > 0, timeout_seconds=10)
        beta.succeed(
            outer_permit,
            mesh_permit,
            f"systemctl kill --kill-whom=all --signal=STOP {control_units}",
        )
        nft(
            beta,
            "add table inet test_partition",
            "add chain inet test_partition out { type filter hook output priority -50; policy accept; }",
            "add rule inet test_partition out ip daddr 192.168.1.1 tcp dport 2379 reject with tcp reset",
        )
        beta.wait_until_fails(outer_permit, timeout=20)
        beta.wait_until_fails(mesh_permit, timeout=20)
        before = probe_count()
        probe_ike()
        owner(west)
        release_reply()
        assert probe_count() == before, "Expired owner passed IKE traffic after its control processes stopped"
        # Even a late worker returning from the partition cannot reuse a grant.
        beta.succeed(f"systemctl kill --kill-whom=all --signal=CONT {control_units}")
        standby(beta)
        nft(beta, "delete table inet test_partition")
        probe_ike()
        round_trip()
        assert probe_count() == before, "Former owner reopened IKE while its standby owned the site"

if floating:
    with subtest("a planned handoff removes the old virtual address and XFRM interface"):
        # Leave the host running so the test can inspect both packet paths
        # after its registrar cleanly relinquishes ownership.
        west.succeed("systemctl stop idr-mesh-agent.service")
        owner(beta)
        standby(west)
        west.wait_until_fails("ip -n idr-mesh-gateway link show dev ipsec0", timeout=20)
        assert not has_vip(west)
        west.succeed('test "$(systemctl show -p Result --value idr-ipsec-vpn-gateway.service)" = success')
else:
    with subtest("a gateway yields ownership when its tunnel goes down while its mesh stays healthy"):
        # Leave both the mesh and lease authority reachable. Simulate the
        # active gateway losing its only route to its IKE peer while charon
        # knows the old SA has ended. It cannot reestablish the tunnel here.
        nft(
            west,
            "add table inet test_uplink",
            "add chain inet test_uplink out { type filter hook output priority -250; policy accept; }",
            "add rule inet test_uplink out ip daddr 192.168.1.3 udp dport { 500, 4500 } drop",
            "add rule inet test_uplink out ip daddr 192.168.1.3 ip protocol esp drop",
        )
        west.succeed("swanctl --terminate --force --ike idr-site-gateway --uri unix:///run/idr-ipsec/charon.vici")
        west.wait_until_fails(vpn_ready, timeout=10)
        owner(beta)
        standby(west)
        nft(west, "delete table inet test_uplink")
        round_trip()
