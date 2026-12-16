import json
from datetime import timedelta

socket = "/run/cabinet-runtime/containerd.sock"
inside = "nsenter --net=/run/idr-network/namespaces/cabinet/namespace"
# CRI exec streams through containerd's private loopback listener.
cri = f"{inside} crictl --config=/dev/null --runtime-endpoint=unix://{socket}"
state = "/var/lib/idr-local-data/cabinet"
secrets = "/run/idr-local-secrets/cabinet"
checkpoint = "/var/lib/idr-kubelet/cabinet/root/cpu_manager_state"
url = "http://127.0.0.1:8080/"


def get(cmd):
    return machine.succeed(cmd).strip()


def switch(tag="", blocked=False):
    root = "/run/booted-system" + (f"/specialisation/{tag}" if tag else "")
    cmd = f"{root}/bin/switch-to-configuration test"
    if blocked:
        machine.fail(cmd)
    else:
        get(cmd)


def container(name):
    # The new HTTP listener can answer before CRI retires the old ID.
    return machine.wait_until_succeeds(
        f"{cri} ps -q --name '^{name}$' | awk 'NR == 1 {{print}} END {{exit NR != 1}}'",
        timeout=timedelta(seconds=60),
    ).strip()


def ready(version):
    machine.wait_for_unit("cabinet.service")
    machine.wait_until_succeeds(
        f"{inside} curl -fsS {url} | grep -Fxq ready-{version}", timeout=timedelta(seconds=60)
    )
    # The Pod itself records a second copy that runs beside it.
    machine.fail(f"test -e {state}/overlap")
    return container("web")


def token():
    value = machine.wait_until_succeeds(
        f"{inside} curl -fsS http://127.0.0.1:8081/token", timeout=timedelta(seconds=60)
    )
    assert value
    return value, container("token")


def clean_stops():
    return int(get(f"(cat {state}/log || true) | wc -l"))


def preparation():
    return json.loads(get("journalctl -b -u cabinet -o cat | grep -F '\"event\":\"idr-local-pods\"' | tail -n 1"))


machine.start()
with subtest("Only the dedicated namespace can reach the local Pod"):
    first = ready("v1")
    machine.fail(f"curl -fsS {url}")
    get(f"{inside} nft list ruleset | grep 'policy drop'")
    resolver = get("awk '/^nameserver/ {print $2}' /run/idr-network-resolv/cabinet.conf")
    assert resolver
    machine.fail(f"{inside} dig +tries=1 +time=1 @{resolver} cabinet.link.idr AAAA")
    machine.fail(f"{inside} ss -lnt | grep -E ':(10248|10250|10255) '")
    machine.fail("systemctl show -p ExecStart cabinet | grep kubeconfig")
    box = get("readlink -f /etc/box")
    get(f"{cri} exec {first} {box} touch /state/kept")
    switch("changed", blocked=True)
    assert ready("v1") == first

with subtest("A kubelet with Pod ranges of its own runs beside one with the defaults"):
    machine.wait_for_unit("ranged.service")
    assert "cap_net_admin" in get("systemctl show cabinet -P CapabilityBoundingSet").split()
    assert "cap_net_admin" not in get("systemctl show ranged -P CapabilityBoundingSet").split()
    # An account on the host would keep the other kubelet from starting.
    machine.fail("getent passwd kubelet")
    get("journalctl -b -u ranged | grep 'User namespace manager mapping' | grep 'offset=16 length=110'")

with subtest("A restart of kubelet keeps the Pods"):
    secret, holder = token()
    assert get(f"stat --format=%u:%a {secrets}/token") == "65532:400"
    get("systemctl restart cabinet")
    assert ready("v1") == first
    assert token() == (secret, holder)
    assert clean_stops() == 0

with subtest("A failure to write a new secret leaves both Pods running"):
    # Hide the installed copy from the next start. The Pod keeps its mount.
    get(f"mount -t tmpfs -o size=4k,mode=0700 tmpfs {secrets} && dd if=/dev/zero of={secrets}/full bs=4096 count=1")
    machine.fail("systemctl restart cabinet")
    get("journalctl -b -u cabinet -o cat | grep -F 'No space left on device'")
    get(f"systemctl stop cabinet && umount {secrets}")
    assert token() == (secret, holder)
    get("systemctl start cabinet")
    assert ready("v1") == first
    assert token() == (secret, holder)

with subtest("An update and a rollback stop the old Pod cleanly before the new one starts"):
    switch("update")
    assert clean_stops() == 1
    assert ready("v2") != first
    report = preparation()
    assert report["stopped"] == 1 and report["secrets_changed"] == 0
    assert report["seconds"] >= report["stop_seconds"] > 1 and report["cpu"] >= 0
    switch()
    assert clean_stops() == 2
    web = ready("v1")
    assert token() == (secret, holder)

with subtest("A rotated secret restarts only the Pod that mounts it"):
    switch("rotated")
    rotated, successor = token()
    assert rotated != secret and successor != holder
    report = preparation()
    assert report["stopped"] == report["secrets_changed"] == 1
    assert ready("v1") == web
    switch()
    assert token()[0] == secret
    assert ready("v1") == web

with subtest("A deployment without Pods admits a change that needs a drain"):
    switch("empty")
    assert get(f"{cri} pods -q") == ""
    assert get(f"ctr -a {socket} -n k8s.io tasks ls -q") == ""
    machine.fail(f"test -e {secrets}/token")
    assert clean_stops() == 3
    switch("changed")
    changed = ready("v1")
    assert json.loads(get(f"cat {checkpoint}"))["policyName"] == "static"
    assert token()[0] == secret
    get(f"{cri} exec {changed} {box} test -f /state/kept")

# The machine boots its base configuration, so the reboot also crosses the
# change that a switch refuses while Pods run.
with subtest("Cold boot recovers from local images and disk without a control plane"):
    get("sync")
    machine.crash()
    machine.start()
    cold = ready("v1")
    assert cold != changed
    assert json.loads(get(f"cat {checkpoint}"))["policyName"] == "none"
    get(f"{cri} exec {cold} {box} test -f /state/kept")
    assert token()[0] == secret
