import json
import shlex
from datetime import timedelta

names = ["east", "west"]
vip = "10.96.0.42"
vip6 = "fd44::42"
box = "/bin/busybox"


def get(cmd):
    return machine.succeed(cmd, timeout=timedelta(seconds=120)).strip()


def put(path, obj):
    raw = obj if isinstance(obj, str) else json.dumps(obj)
    get(f"printf %s {shlex.quote(raw)} > {path}")


def ctl(n, cmd):
    return f"kubectl --kubeconfig=/run/kubeconfig-{n} {cmd}"


def create(n, obj):
    put("/run/obj", obj)
    get(ctl(n, "create -f /run/obj"))


def ns(n, cmd):
    return f"ip netns exec idr-{n} {cmd}"


def issue(user):
    put("/run/pki/extensions", "subjectAltName=DNS:api.test,IP:10.203.0.1" if user == "api" else "extendedKeyUsage=clientAuth")
    get(f"cd /run/pki && openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout {user}.key -out req -subj /CN={user} && openssl x509 -req -in req -CA ca -CAkey ca.key -CAcreateserial -extfile extensions -out {user}.crt")


def node(n):
    return f"{n}.222222222222.mesh"


def publish_internal_ip(cluster, name, address):
    patch = shlex.quote(json.dumps(dict(status=dict(addresses=[dict(type="InternalIP", address=address)]))))
    get(ctl(cluster, f"patch node {name} --subresource=status --type=merge -p {patch}"))


def publish(n, **changes):
    directory = f"/run/worker-{n}"
    addresses = ["172.22.0.2"] if n == "east" else ["10.203.0.3", "fd31:1::3"]
    get(f"install -dm700 {directory}")
    put(f"{directory}/next", dict(version=1, nodeName=node(n), nodeIPs=addresses) | changes)
    get(f"chmod 600 {directory}/next && mv {directory}/next {directory}/identity.json")


def issue_token(kind, name):
    directory = "/run/agent-token-west"
    command = ctl("west", f"create token {node('west')} --bound-object-kind {kind} --bound-object-name {name}")
    get(f"umask 077; {command} >{directory}/next && mv {directory}/next {directory}/token")


def setup():
    global box
    box = get("readlink -f /etc/probe-busybox")
    get(
        "openssl genrsa -out /run/sa.key 2048; gzip -dc /etc/probe-image >/run/image.tar"
    )
    get("mkdir -p /run/pki; cd /run/pki; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca.key -out ca -subj /CN=ca")
    for user in ["api", *names]:
        issue(user)
    get("ip link add fabric type bridge; ip link set fabric up; ip addr add 172.22.0.1/24 dev fabric")
    for i, n in enumerate(names):
        dev = f"peer-{n}"
        get(
            f"ip link add port-{n} type veth peer name {dev}; ip link set port-{n} master fabric; ip link set port-{n} up; ip link set {dev} netns idr-{n}"
        )
        get(ns(n, f"ip link set {dev} name eth0"))
        get(ns(n, "ip link set eth0 up"))
        if n == "east":
            get(ns(n, "ip addr add 172.22.0.2/24 dev eth0"))
        else:
            # Mirror the mesh's L3 device. Peer transport belongs to the node check.
            get(ns(n, "ip link add idr-mesh type wireguard"))
            get(ns(n, "ip link set idr-mesh mtu 1420 up"))
            get(ns(n, "ip -6 addr add fd31:1::3/128 dev idr-mesh nodad"))
            get(ns(n, "ip -6 route add fd31:1::/64 dev idr-mesh"))
        get(f"mkdir -p /run/api-{n}")
        put(
            f"/run/kubeconfig-{n}",
            dict(
                kind="Config",
                apiVersion="v1",
                users=[dict(name="client", user={"client-certificate": f"/run/pki/{n}.crt", "client-key": f"/run/pki/{n}.key"})],
                clusters=[
                    dict(
                        name="probe",
                        cluster={
                            "server": f"https://10.203.0.1:{6443 + i}",
                            "certificate-authority": "/run/pki/ca",
                        },
                    )
                ],
                contexts=[
                    dict(name="here", context=dict(cluster="probe", user="client"))
                ],
                **{"current-context": "here"},
            ),
        )
        get(f"chmod 600 /run/kubeconfig-{n}; systemctl start api-{n}")
        machine.wait_for_unit(f"rt{n}.service")
        get(
            f"ctr -a /run/rt{n}/containerd.sock -n k8s.io images import --local /run/image.tar"
        )
        put(
            f"/run/{n}.json",
            dict(
                kind="KubeletConfiguration",
                apiVersion="kubelet.config.k8s.io/v1beta1",
                cgroupRoot="/" + n,
                cgroupDriver="systemd",
                containerRuntimeEndpoint=f"unix:///run/rt{n}/containerd.sock",
                podLogsDir=f"/var/log/pods-{n}",
                nodeStatusUpdateFrequency="5s",
            ),
        )
        machine.wait_until_succeeds(
            ctl(n, "get --raw=/readyz"), timeout=timedelta(seconds=60)
        )
        get(ctl(n, "create -f /etc/crds/"))
        get(f"systemctl start kl{n}")
        machine.wait_until_succeeds(
            ctl(n, f"get node {node(n)}"), timeout=timedelta(seconds=60)
        )
        cidr = f"10.{61 + i}.0.0/24"
        cidrs = [cidr, "fd63::/112"] if n == "west" else [cidr]
        patch = shlex.quote(json.dumps(dict(spec=dict(podCIDR=cidr, podCIDRs=cidrs))))
        get(ctl(n, f"patch node {node(n)} --type=merge -p {patch}"))
        if n == "east":
            for bad in [dict(version=2), dict(nodeIPs=["172.22.0.2", "172.22.0.2"]), dict(nodeIPs=["192.0.2.1"])]:
                publish(n, **bad)
                machine.fail(f"systemctl start cilium-{n}")
                get(f"systemctl stop cilium-{n}")
        else:
            get("install -d -m 0700 /run/agent-token-west")
            get(ctl(n, f"create serviceaccount {node(n)}"))
            get(ctl(n, "create secret generic first"))
            issue_token("Secret", "first")
        publish(n)
        get(f"systemctl start cilium-{n}")


def agent(n, cmd):
    return f"nsenter -t $(systemctl show -p MainPID --value cilium-{n}) -m -n -r -- /usr/bin/cilium-dbg {cmd}"


def restored():
    machine.wait_until_succeeds(agent("east", "status --brief | grep -x OK"), timeout=timedelta(seconds=90))
    machine.wait_until_succeeds(
        agent("east", "endpoint list -o json") + " | jq -e 'map(select(.status.state == \"ready\")) | length >= 3'",
        timeout=timedelta(seconds=90),
    )


def hosts():
    return get("nsenter -t $(systemctl show -p MainPID --value cilium-west) -m -n -r -- /usr/bin/getent hosts local-api.test").split()[0]


def startpods(n):
    get(ctl(n, f"wait --for=condition=Ready node/{node(n)} --timeout=80s"))
    for role in ["server", "client"]:
        command = (
            [box, "sleep", "86400"]
            if role == "client"
            else [
                box,
                "sh",
                "-c",
                f"echo {n} > /index.html; exec {box} httpd -f -p 8080 -h /",
            ]
        )
        create(
            n,
            dict(
                apiVersion="v1",
                kind="Pod",
                metadata=dict(name=role, labels=dict(app=role)),
                spec=dict(
                    nodeName=node(n),
                    dnsPolicy="Default",
                    automountServiceAccountToken=False,
                    terminationGracePeriodSeconds=0,
                    restartPolicy="Never",
                    containers=[
                        dict(
                            name="app",
                            image="local.test/probe:v1",
                            imagePullPolicy="Never",
                            command=command,
                        )
                    ],
                ),
            ),
        )


def podip(n, role):
    return get(ctl(n, f"get pod {role} -o jsonpath='{{.status.podIP}}'"))


def expose(n, service="web", ip=vip):
    get(ctl(n, "wait --for=condition=Ready pod --all --timeout=90s"))
    families = ["IPv4", "IPv6"] if n == "west" else ["IPv4"]
    addresses = get(ctl(n, "get pod server -o jsonpath='{.status.podIPs[*].ip}'")).split()
    assert len(addresses) == len(families), addresses
    create(
        n,
        dict(
            apiVersion="v1",
            kind="Service",
            metadata=dict(name=service),
            spec=dict(
                clusterIP=ip, clusterIPs=[ip, vip6] if n == "west" else [ip],
                ipFamilies=families, ipFamilyPolicy="RequireDualStack" if n == "west" else "SingleStack",
                ports=[dict(name="http", port=80, targetPort=8080)]
            ),
        ),
    )
    for family, address in zip(families, addresses, strict=True):
        create(
            n,
            dict(
                apiVersion="discovery.k8s.io/v1",
                kind="EndpointSlice",
                metadata=dict(
                    name=service + "-" + family.lower(), labels={"kubernetes.io/service-name": service}
                ),
                addressType=family,
                ports=[dict(name="http", port=8080, protocol="TCP")],
                endpoints=[dict(addresses=[address], nodeName=node(n), conditions=dict(ready=True))],
            ),
        )


def podcmd(n, ip=vip):
    return (
        f"crictl --config=/dev/null --runtime-endpoint=unix:///run/rt{n}/containerd.sock exec $("
        f"crictl --config=/dev/null --runtime-endpoint=unix:///run/rt{n}/containerd.sock ps --label io.kubernetes.pod.name=client -q) {box} wget -T 3 -qO- http://{ip}/"
    )


def check(n):
    assert get(ns(n, podcmd(n))) == n
    if n == "west":
        assert get(ns(n, podcmd(n, f"[{vip6}]"))) == n


def host(n, address=vip):
    return f"systemd-run -q --wait --pipe --slice={n}.slice -p NetworkNamespacePath=/run/netns/idr-{n} $(which curl) -sSf --max-time 3 http://{address}/"


def hooks(cg):
    return [
        prog["id"]
        for prog in json.loads(get(f"bpftool -j cgroup show /sys/fs/cgroup/{cg}"))
        if prog["name"] == "cil_sock4_connect"
    ]


def mapid(n):
    return get(
        f"bpftool -j map show pinned /run/idr-cilium/cilium-{n}/bpf/tc/globals/cilium_lb4_services_v2 | jq -r .id"
    )


def state(n):
    return (
        get(f"systemctl show cilium-{n} -p InvocationID --value"),
        mapid(n),
        get(
            ctl(
                n,
                "get pods -o jsonpath='{.items[*].status.containerStatuses[*].containerID} {.items[*].status.podIPs[*].ip}'",
            )
        ),
    )


machine.start()
machine.wait_for_unit("multi-user.target")
kernel = "sysctl -n kernel.timer_migration kernel.unprivileged_bpf_disabled"
get("sysctl -qw kernel.timer_migration=1")
policy = get(kernel)
assert policy == "1\n2"
with subtest("Separate APIs, network namespaces, slices and BPF mounts"):
    setup()
    for worker in names:
        machine.wait_until_succeeds(
            agent(worker, "status --brief | grep -x OK"), timeout=timedelta(seconds=90)
        )
        if worker == "west":
            token = "/run/agent-token-west/token"
            bound = "/proc/$(systemctl show cilium-west -p MainPID --value)/root/auth/agent-token/token"
            west_invocation = get("systemctl show cilium-west -p InvocationID --value")
            get(f"cmp {token} {bound}")
            machine.fail(f"touch {bound}")
            get(f"umask 077; sed 's/^/Authorization: Bearer /' {token} >/run/previous-header")
            issue_token("Node", node(worker))
            get(f"cmp {token} {bound}")
        startpods(worker)
    for worker in names:
        expose(worker)
    get(ns("west", "ip -6 addr show dev idr-mesh | grep fd31:1::3"))
    get("grep -x ipv6 /run/idr-cilium/cilium-west/root/config/underlay-protocol")
    get(agent("west", "status --verbose | grep -E 'Devices:.*idr-mesh.*fd31:1::3'"))
    for n in names:
        get(ctl(n, f"get ciliumnode {node(n)}"))
        get(f"test -s /run/idr-cilium/cilium-{n}/run/cni/05-cilium.conflist")
        assert get(agent(n, "status --brief")) == "OK"
        assert get(f"cat /sys/class/net/port-{n}/ifindex") == get(
            f"cat /run/idr-cilium/cilium-{n}/sys/class/net/eth0/iflink"
        )
    assert get(health) == "OK"
    assert get("cat /run/idr-cilium/cilium-west/root/config/ipv6-node") == "fd31:1::3"
    assert hosts() == "127.0.0.2"
    assert get(kernel) == policy
    assert get(ns("east", "sysctl -n net.ipv4.ip_forward")) == "1"
    before = {worker: state(worker) for worker in names}
    assert before["east"][1] != before["west"][1]
with subtest("Overlapping ClusterIPs return different backends"):
    assert hooks("") == []
    for worker in names:
        assert len(hooks(worker + ".slice")) == 1
        machine.wait_until_succeeds(
            ns(worker, podcmd(worker)), timeout=timedelta(seconds=40)
        )
        check(worker)
        assert get(host(worker)) == worker
        machine.fail(ns(worker, f"curl -fsS --max-time 2 http://{vip}/"))
        assert (
            get(ns(worker, podcmd(worker, podip(worker, "server") + ":8080"))) == worker
        )
        other = names[1 - names.index(worker)]
        machine.fail(ns(worker, podcmd(worker, podip(other, "server") + ":8080")))
        check(worker)
    assert hooks("east.slice") != hooks("west.slice")
    assert get(host("west", f"[{vip6}]")) == "west"
    machine.fail(f"curl -fsS --max-time 2 http://{vip}/")

switch = "/run/booted-system/specialisation/retired/bin/switch-to-configuration test"
with subtest("A live Cilium upgrade keeps the Pods, their addresses and their Service"):
    version = agent("east", "version -o json")
    assert old_version != new_version
    assert json.loads(get(version))["Daemon"]["Version"] == old_version
    # A single curl exits on the first failed request. Require a reply both
    # before the switch and after the new agent has taken over.
    get("systemd-run -q --unit=traffic --slice=east.slice -p NetworkNamespacePath=/run/netns/idr-east "
        "-p StandardOutput=file:/run/replies $(which curl) -fsSN --fail-early --max-time 3 --rate 5/s "
        f"'http://{vip}/?[1-1000]'")
    replies = "grep -cx east /run/replies"
    machine.wait_until_succeeds(replies, timeout=timedelta(seconds=10))
    get(switch.replace("retired", "upgraded"))
    restored()
    assert json.loads(get(version))["Daemon"]["Version"] == new_version
    count = get(replies)
    machine.wait_until_succeeds(f"test $({replies}) -gt {count}", timeout=timedelta(seconds=10))
    get("systemctl stop traffic")
    upgraded = state("east")
    assert upgraded[0] != before["east"][0] and upgraded[2] == before["east"][2]
    before["east"] = upgraded
    assert state("west") == before["west"]
    check("east")
with subtest("The NodePort stays off the worker's private address"):
    get(ctl("east", """patch service web --type=merge -p '{"spec":{"type":"NodePort","ports":[{"name":"http","port":80,"targetPort":8080,"nodePort":32125}]}}'"""))
    machine.wait_until_succeeds(agent("east", "service list | grep 32125"), timeout=timedelta(seconds=30))
    check("east")
    machine.fail(agent("east", "bpf lb list | grep -F '172.22.0.2:32125'"))
    machine.fail("curl -fsS --max-time 3 http://172.22.0.2:32125/")
with subtest("Agent restart keeps both datapaths and workloads"):
    old_hook = hooks("east.slice")
    links = get("ip -n idr-east -j link | jq -r '.[] | select(.ifname | startswith(\"lxc\")) | .ifname'").split()
    assert len(links) == 2
    for link in links:
        get(ns("east", f"tc filter show dev {link} ingress | grep cil_from_container-{link}"))
    for target in [switch, switch.replace("retired", "reassigned"), switch.replace("retired", "netkit")]:
        code, output = machine.execute(target + " 2>&1")
        assert code and "Drain Cilium endpoints" in output, output
    assert state("east") == before["east"]
    get("systemctl stop cilium-east")
    for worker in names:
        check(worker)
    # A dependency restart propagates to the mount owner and the runtime.
    pending = "/run/idr-cilium/cilium-east/run/deleteQueue/pending"
    get(f"touch {pending}")
    get(f"systemctl restart {lifetime}")
    get(f"test -f {pending} && rm {pending}")
    assert mapid("east") == before["east"][1]
    assert hooks("east.slice") == old_hook
    assert get(host("east")) == "east"
    machine.wait_for_unit("rteast.service")
    machine.fail(switch)
    publish("east", nodeName=node("replacement"))
    machine.fail("systemctl start cilium-east")
    get("systemctl stop cilium-east")
    publish("east")
    previous = get("sha256sum /run/pki/east.crt")
    issue("east")
    assert previous != get("sha256sum /run/pki/east.crt")
    # A verified assignment does not require another API read to launch.
    get("ip -n idr-east rule add priority 1 to 10.203.0.1/32 unreachable")
    machine.fail(ns("east", "curl -k --max-time 2 https://10.203.0.1:6443/readyz"))
    get("systemctl start cilium-east")
    get("ip -n idr-east rule del priority 1 to 10.203.0.1/32 unreachable")
    restored()
    after = state("east")
    assert after[0] != before["east"][0] and after[1:] == before["east"][1:]
    get("cmp /run/pki/east.crt /proc/$(systemctl show cilium-east -p MainPID --value)/root/auth/cert")
    assert len(hooks("east.slice")) == 1 and hooks("east.slice") != old_hook
    extra = "10.96.0.43"
    expose("east", "fresh", extra)
    machine.wait_until_succeeds(
        ns("east", podcmd("east", extra)), timeout=timedelta(seconds=30)
    )
    assert get(ns("east", podcmd("east", extra))) == "east"
    machine.fail(ns("west", podcmd("west", extra)))
    assert state("west") == before["west"]
    for worker in names:
        check(worker)
        assert get(host(worker)) == worker
with subtest("Force new API watches after revoking the previous agent token"):
    previous = "curl -so /dev/null -w '%{http_code}' --cacert /run/pki/ca -H @/run/previous-header https://10.203.0.1:6444/api"
    assert get(previous) == "200"
    get(ctl("west", "delete secret first"))
    # Drop old watches and the server's authentication cache together.
    get("systemctl kill -s KILL api-west; systemctl restart api-west")
    machine.wait_until_succeeds(ctl("west", "get --raw=/readyz"), timeout=timedelta(seconds=60))
    assert get(previous) == "401"
    assert get("systemctl show cilium-west -p InvocationID --value") == west_invocation
with subtest("A single agent on each host network keeps the uplink policy"):
    get("sysctl -qw net.ipv4.ip_forward=0")
    get("sysctl -qw net.ipv4.fib_multipath_use_neigh=0")
    get("ip netns exec physical sysctl -qw net.ipv4.ip_forward=0")
    create("west", dict(apiVersion="v1", kind="Service", metadata=dict(name="edge"),
                        spec=dict(type="LoadBalancer", clusterIP="10.96.0.57", ipFamilyPolicy="RequireDualStack",
                                  externalTrafficPolicy="Local", healthCheckNodePort=32123,
                                  ports=[dict(port=8077, nodePort=32124)])))
    for i, placement in enumerate(["root", "physical"], 1):
        ip = "ip -n physical" if i == 2 else "ip"
        address = f"172.23.0.{i}"
        get(f"{ip} link add node0 type dummy; {ip} link set node0 up; {ip} addr add {address}/24 dev node0")
        create("west", dict(apiVersion="v1", kind="Node", metadata=dict(name=placement),
                            spec=dict(podCIDR=f"10.{70+i}.0.0/24")))
        if placement == "root":
            get("tc qdisc add dev node0 ingress")
            machine.fail("systemctl start cilium-root")
            get("systemctl stop cilium-root; tc qdisc show dev node0 | grep ingress")
            get("tc qdisc del dev node0 ingress; systemctl reset-failed cilium-root || true")
        else:
            publish_internal_ip("west", placement, "172.23.0.99")
            machine.fail("systemctl start cilium-physical")
            get("systemctl stop cilium-physical")
            assert get("jq -r .verified /run/idr-cilium/cilium-physical/owner.json") == "false"
        publish_internal_ip("west", placement, address)
        get(f"systemctl start cilium-{placement}")
    for placement in ["root", "physical"]:
        machine.wait_until_succeeds(
            agent(placement, "status --brief | grep -x OK"), timeout=timedelta(seconds=60)
        )
        pid = get(f"systemctl show cilium-{placement} -p MainPID --value")
        get(f"nsenter -t {pid} -n ip link show cilium_host")
        assert get(f"nsenter -t {pid} -n sysctl -n net.ipv4.ip_forward") == "0"
    machine.fail("iptables-nft-save | grep CILIUM_")
    assert hooks("noderoot.slice") == []
    machine.wait_until_succeeds(
        agent("physical", "service list | grep -F '10.96.0.57:8077'"), timeout=timedelta(seconds=30)
    )
    machine.wait_until_succeeds("bpftool cgroup show /sys/fs/cgroup/nodephysical.slice | grep cil_sock4_connect")
    # West has to observe this new Service after the token rotation. Only
    # physical has opted in to NodePorts and wildcard health listeners.
    machine.wait_until_succeeds(agent("west", "service list | grep -F '10.96.0.57:8077'"), timeout=timedelta(seconds=30))
    machine.wait_until_succeeds(agent("physical", "bpf lb list | grep -F '172.23.0.2:32124'"), timeout=timedelta(seconds=30))
    machine.fail(agent("west", "bpf lb list | grep -F 'fd31:1::3]:32124'"))
    listener = "ss -Hlnt 'sport = :32123' | grep 32123"
    machine.wait_until_succeeds("ip netns exec physical " + listener, timeout=timedelta(seconds=20))
    machine.fail(ns("west", listener))
    machine.wait_until_succeeds("tc filter show dev node0 ingress | grep cil_from_netdev", timeout=timedelta(seconds=30))
    assert get(kernel) == policy
    assert get("sysctl -n net.ipv4.fib_multipath_use_neigh") == "0"
    check("west")
with subtest("An agent that never becomes ready does not block its correction"):
    create("west", dict(apiVersion="v1", kind="Node", metadata=dict(name="unused"),
                        spec=dict(podCIDR="10.73.0.0/24")))
    publish_internal_ip("west", "unused", "10.203.0.4")
    get("systemctl start cilium-unused")
    unused = "/run/idr-cilium/cilium-unused"
    machine.wait_until_succeeds(f"test -e {unused}/run/cni/05-cilium.conflist && ls {unused}/bpf | grep .", timeout=timedelta(seconds=60))
    identity = f"jq -r .identity {unused}/owner.json"
    unused_owner = get(identity)
    get("systemctl stop cilium-unused")
    machine.fail(f"test -e {unused}/run/cilium.sock")
with subtest("Drain before releasing the worker's pins and network devices"):
    cri = "crictl --config=/dev/null --runtime-endpoint=unix:///run/rteast/containerd.sock"
    sandboxes = get(cri + " pods -q").split()
    assert len(sandboxes) == 2
    get(ctl("east", "delete pods --all --timeout=40s"))
    # The CRI status can change before the CNI delete command has returned.
    for sandbox in sandboxes:
        machine.wait_until_succeeds(
            f"journalctl -u rteast -o cat --no-pager | grep -E 'StopPodSandbox for .*{sandbox}.*returns successfully'",
            timeout=timedelta(seconds=60),
        )
    machine.fail("ip -n idr-east -br link | grep '^lxc'")
    get("systemctl stop kleast")
    get(cri + " rmp -a")
    assert get(cri + " pods -q") == ""
    # Delay the kubelet status update past two starts. The failed first
    # check must not cache the new address as a verified assignment.
    get("systemctl stop cilium-east")
    new_ip = "172.22.0.22"
    get("ip -n idr-east addr del 172.22.0.2/24 dev eth0")
    get(f"ip -n idr-east addr add {new_ip}/24 dev eth0")
    publish("east", nodeIPs=[new_ip])
    for _ in range(2):
        machine.fail("systemctl start cilium-east")
        get("systemctl stop cilium-east")
        assert get("jq -r .verified /run/idr-cilium/cilium-east/owner.json") == "false"
    publish_internal_ip("east", node("east"), new_ip)
    get("systemctl start cilium-east")
    machine.wait_until_succeeds(
        ctl("east", f"get ciliumnode {node('east')} -o json") + f""" | jq -e '.spec.addresses | any(.type == "InternalIP" and .ip == "{new_ip}")'""",
        timeout=timedelta(seconds=60),
    )
    assert mapid("east") == before["east"][1]
    machine.fail(switch)
    get("touch /run/closed-east")
    get("ip -n idr-east link add lxc12345 type dummy")
    get(ns("east", "iptables-nft-save | grep CILIUM_"))
    get("systemd-run --unit=holder $(which unshare) --mount --propagation private $(which sleep) infinity")
    holder = "nsenter -t $(systemctl show -p MainPID --value holder) -m -- "
    bpf = "/run/idr-cilium/cilium-east/bpf"
    machine.wait_until_succeeds(holder + f"findmnt -n -M {bpf} -o PROPAGATION | grep private")
    get(holder + f"test -d {bpf}/cilium/socketlb")
    # Its namespace stays, so the switch has to remove the L7 proxy's rules.
    proxy_rules = "ip -n idr-east rule | grep 'lookup 2004'"
    get(proxy_rules)
    get(switch)
    machine.fail(proxy_rules)
    get(holder + f"mountpoint {bpf}")
    machine.fail(holder + f"test -e {bpf}/cilium")
    machine.fail("mountpoint /run/idr-cilium/cilium-east/bpf")
    machine.fail("mountpoint /run/idr-cilium/cilium-east/sys")
    machine.fail("test -e /run/idr-cilium/cilium-east/run/cni/05-cilium.conflist")
    machine.wait_until_fails(
        "bpftool map show id " + before["east"][1], timeout=timedelta(seconds=20)
    )
    assert hooks("east.slice") == []
    assert hosts() == "127.0.0.3"
    assert get(kernel) == policy
    assert get("sysctl -n net.ipv4.ip_forward") == "0"
    machine.fail("tc filter show dev node0 ingress | grep cil_from_netdev")
    get("systemctl start cilium-unused")
    machine.wait_until_succeeds(agent("unused", "status --brief | grep -x OK"), timeout=timedelta(seconds=60))
    assert get(identity) != unused_owner
    get(ctl("west", "get ciliumnode unused"))
    get("ip -n idr-east link show lxc12345")
    machine.fail("ip -n idr-east -br link | grep '^cilium_'")
    for ip in ["ip", "ip -n physical"]:
        machine.fail(f"{ip} link show cilium_host")
        get(f"{ip} link show node0")
    machine.fail(ns("east", "iptables-nft-save | grep CILIUM_"))
    get(ns("east", "iptables-nft-save | grep KUBE-"))
    assert state("west") == before["west"]
    check("west")
    assert get(host("west")) == "west"
    assert len(hooks("west.slice")) == 1 and hooks("") == []
