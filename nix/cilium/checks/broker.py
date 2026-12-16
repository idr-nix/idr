import json
import shlex
from datetime import timedelta

wait = timedelta(seconds=120)


def get(cmd):
    return host.succeed(cmd, timeout=timedelta(seconds=150)).strip()


def eventually(cmd):
    return host.wait_until_succeeds(cmd, timeout=wait).strip()


def put(path, obj):
    raw = obj if isinstance(obj, str) else json.dumps(obj)
    get(f"printf %s {shlex.quote(raw)} > {path}")


def ctl(cmd):
    return f"kubectl --kubeconfig=/run/kubeconfig {cmd}"


def create(kind, name, api="v1", labels=None, **fields):
    put("/run/obj", dict(apiVersion=api, kind=kind, metadata=dict(name=name, labels=labels or {})) | fields)
    get(ctl("create -f /run/obj"))


def net(worker):
    return "ip netns exec " + ("physical" if worker == "lan" else "idr-west")


def inside(worker, cmd):
    """Runs as root of the worker, in its namespaces and its cgroup."""
    return f"nsenter -t $(cat /run/init-{worker}) --user --mount --net --pid --uts --ipc --cgroup --join-cgroup --root --wdns=/ -- env PATH=/run/current-system/sw/bin {cmd}"


def agent(worker, cmd):
    return f"nsenter -t $(systemctl show -p MainPID --value cilium-{worker}) -m -n -r -- /usr/bin/cilium-dbg {cmd}"


def cri(worker, cmd):
    return inside(worker, f"crictl --config=/dev/null --timeout=150s --runtime-endpoint=unix:///run/containerd/containerd.sock {cmd}")


def endpoints(worker):
    found = json.loads(get(agent(worker, "endpoint list -o json")))
    return {e["status"]["external-identifiers"].get("cni-attachment-id") for e in found} - {None}


def records(worker):
    return set(get(f"ls /run/idr-cni/cilium-{worker}/records").split())


class Pod:
    slots = 0

    def __init__(self, worker, name, labels=None):
        self.worker, self.name = worker, name
        create("Pod", name, labels=labels or dict(app=name), spec=dict(nodeName=worker, containers=[dict(name="app", image="local.test/probe:v1")]))
        self.uid = get(ctl(f"get pod {name} -o jsonpath={{.metadata.uid}}"))
        Pod.slots += 1
        # Each Pod has a user namespace of its own, below the worker's.
        ids = [dict(host_id=Pod.slots * 65536 % 458752 + 65536, container_id=0, length=65536)]
        sandbox = dict(
            metadata=dict(name=name, namespace="default", uid=self.uid, attempt=0),
            hostname=name,
            dns_config=dict(servers=["192.0.2.53"]),
            log_directory="/var/log/pods",
            linux=dict(security_context=dict(namespace_options=dict(pid=1, userns_options=dict(mode=0, uids=ids, gids=ids)))),
        )
        self.config = f"/tmp/{name}.json"
        get(inside(worker, "sh -c " + shlex.quote(f"printf %s {shlex.quote(json.dumps(sandbox))} > {self.config}")))
        self.id = ""

    def run(self):
        self.id = get(cri(self.worker, f"runp {self.config}"))
        info = json.loads(get(cri(self.worker, f"inspectp {self.id}")))
        self.ip = info["status"]["network"]["ip"]
        self.pid = info["info"]["pid"]
        self.netns = [n["path"] for n in info["info"]["runtimeSpec"]["linux"]["namespaces"] if n["type"] == "network"][0]
        get(ctl(f"patch pod {self.name} --subresource=status --type=merge -p ") + shlex.quote(json.dumps(dict(status=dict(phase="Running", hostIP=dict(lan="192.168.1.1", west="172.22.0.2")[self.worker], podIP=self.ip, podIPs=[dict(ip=self.ip)])))))
        return self

    def start(self):
        run = f"{cri(self.worker, f'runp {self.config}')} >/run/{self.name} 2>/run/{self.name}.err"
        get(f"({run} && echo 0 >/run/{self.name}.code || echo 1 >/run/{self.name}.code) >/dev/null 2>&1 &")

    def curl(self, url):
        return inside(self.worker, f"nsenter -t {self.pid} --net curl -fsS -m 5 {url}")

    def attachment(self):
        return f"cni-attachment-id:{self.id}:eth0"


def serves(check, name):
    """Retries until the datapath has the route or Service, then compares."""
    assert eventually(check) == name


def page(address):
    return f"http://{address}/cgi-bin/name"


def broker_log(text):
    eventually(f"journalctl -u 'cilium-*-broker.service' -o cat --no-pager | grep -F {shlex.quote(text)}")


def setup():
    get("mkdir -p /run/pki; cd /run/pki; openssl genrsa -out sa.key 2048; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca.key -out ca -subj /CN=ca")
    for user in ["api", "agent"]:
        put("/run/pki/extensions", "subjectAltName=DNS:api.test,IP:10.203.0.1" if user == "api" else "extendedKeyUsage=clientAuth")
        get(f"cd /run/pki && openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout {user}.key -out req -subj /CN={user} && openssl x509 -req -in req -CA ca -CAkey ca.key -CAcreateserial -extfile extensions -out {user}.crt")
    put("/run/kubeconfig", {
        "kind": "Config", "apiVersion": "v1", "current-context": "here",
        "users": [dict(name="client", user={"client-certificate": "/run/pki/agent.crt", "client-key": "/run/pki/agent.key"})],
        "clusters": [dict(name="probe", cluster={"server": "https://10.203.0.1:6443", "certificate-authority": "/run/pki/ca"})],
        "contexts": [dict(name="here", context=dict(cluster="probe", user="client"))],
    })
    # The private namespace reaches its neighbour only over this link, as a
    # mesh worker reaches its peers only over the mesh.
    get("ip -n physical link add to-west type veth peer name eth0 netns idr-west")
    get("ip -n physical addr add 172.22.0.1/24 dev to-west; ip -n physical link set to-west up")
    get("ip -n idr-west addr add 172.22.0.2/24 dev eth0; ip -n idr-west link set eth0 up; ip -n idr-west route add 192.168.1.1/32 via 172.22.0.1")
    get("systemctl start --no-block api")
    eventually(ctl("get --raw=/readyz"))
    get(ctl("create -f /etc/crds/"))
    for i, (worker, address) in enumerate(dict(lan="192.168.1.1", west="172.22.0.2").items(), 61):
        create("Node", worker, spec=dict(podCIDR=f"10.{i}.0.0/24", podCIDRs=[f"10.{i}.0.0/24"]))
        get(ctl(f"patch node {worker} --subresource=status --type=merge -p ") + shlex.quote(json.dumps(dict(status=dict(addresses=[dict(type="InternalIP", address=address)])))))
    # The runtime may ask before there is an agent or a network configuration.
    for worker in views:
        get(f"systemctl start worker-{worker}")
        eventually(cri(worker, "version"))
        get(inside(worker, "sh -c 'gzip -dc /etc/probe-image | ctr -n k8s.io images import --local -'"))
        assert not json.loads(get(cri(worker, "info")))["status"]["conditions"][1]["status"]
    get("systemctl start cilium-lan cilium-west")
    eventually(net("west") + " curl -fsS http://127.0.0.1:937/metrics -o /dev/null")
    for worker in views:
        eventually(agent(worker, "status --brief | grep -x OK"))
        eventually(cri(worker, "info") + " | jq -e '.status.conditions[] | select(.type == \"NetworkReady\").status'")


start_all()
peer.wait_for_unit("multi-user.target")
host.wait_for_unit("multi-user.target")
peer.succeed("mkdir -p /srv/cgi-bin; echo lan-peer > /srv/cgi-bin/name; systemd-run python3 -m http.server 8000 --directory /srv")
uplink = net("lan") + " sh -c 'ip -o addr show dev eth1 scope global; ip link show eth1 | tail -1; ip route show dev eth1'"
with subtest("Workers wait for the network"):
    setup()
untouched = get(uplink)
with subtest("The worker holds no authority over its network or the agent"):
    for worker in views:
        assert get(inside(worker, "stat -Lc %i /proc/self/ns/net")) == get(net(worker) + " stat -Lc %i /proc/self/ns/net")
        for denied in ["ip link add v0 type veth peer name v1", "nft list ruleset", "sysctl -w net.ipv4.ip_forward=0"]:
            host.fail(inside(worker, denied))
        assert set(get(inside(worker, "ls /run/cilium")).split()) == {"bin", "cni", "cni.sock"}
        assert not get(inside(worker, "find /run /srv -name cilium.sock"))
        host.fail(inside(worker, "touch /run/cilium/cni/99.conflist"))
with subtest("Isolated Pods of both workers communicate"):
    a, b = Pod("lan", "a").run(), Pod("lan", "b").run()
    c = Pod("west", "c").run()
    pods = [a, b, c]
    for pod in pods:
        assert pod.attachment().removeprefix("cni-attachment-id:") in endpoints(pod.worker)
        assert get(inside(pod.worker, f"nsenter -t {pod.pid} --net ip -br link show eth0"))
    for source in pods:
        for target in pods:
            if source != target:
                serves(source.curl(page(target.ip + ":8080")), target.name)
    create("Service", "web", spec=dict(type="NodePort", clusterIP="10.96.0.42", ports=[dict(port=80, targetPort=8080, nodePort=32080)]))
    create("EndpointSlice", "web", api="discovery.k8s.io/v1", labels={"kubernetes.io/service-name": "web"}, addressType="IPv4",
           ports=[dict(name="", port=8080)], endpoints=[dict(addresses=[b.ip], conditions=dict(ready=True), nodeName="lan")])
    serves(a.curl(page("10.96.0.42")), "b")
    serves(c.curl(page("10.96.0.42")), "b")
    for worker in views:
        serves(inside(worker, "curl -fsS -m 5 " + page("10.96.0.42")), "b")
    assert peer.wait_until_succeeds("curl -fsS -m 5 " + page("192.168.1.1:32080"), timeout=wait).strip() == "b"
    serves(a.curl("http://192.168.1.2:8000/cgi-bin/name"), "lan-peer")


def request(pod, command, /, **changes):
    body = dict(version=1, command=command, sandbox=pod.id, interface="eth0", network=pod.netns.rsplit("/")[-1],
                pod=dict(namespace="default", name=pod.name, uid=pod.uid)) | changes
    return json.dumps({k: v for k, v in body.items() if v is not None})


def ask(worker, message, *files, held=None):
    """Sends a request as root of the worker. The shell holds a file of the
    host open that the worker could not open itself."""
    command = inside(worker, shlex.join(["python3", "/etc/request.py", "/run/cilium/cni.sock", message, *files]))
    reply = json.loads(get(command if held is None else f"exec 9<{held}; {command}"))
    return reply["status"], json.loads(reply["output"]) if reply["output"] else None


def refuse(worker, message, *files, **kwargs):
    status, error = ask(worker, message, *files, **kwargs)
    assert status == 1 and error["code"] == 100, (status, error)


def everyone(*members):
    for pod in members:
        serves(inside(pod.worker, "curl -fsS -m 5 " + page(pod.ip + ":8080")), pod.name)


fresh = "f" * 64
with subtest("The broker refuses what does not belong to the caller"):
    own = f"/proc/{a.pid}/ns/net"
    before = endpoints("lan"), records("lan")
    for files in [["/proc/self/ns/net"], ["/proc/self/ns/user"], ["/etc/hosts"], [], [own, own]]:
        refuse("lan", request(a, "ADD", sandbox=fresh), *files)
    # A namespace of the other worker, and one of the host.
    foreign = f"/proc/$(cat /run/init-west)/root/proc/{c.pid}/ns/net"
    for held in [foreign, "/proc/1/ns/net"]:
        refuse("lan", request(a, "ADD", sandbox=fresh), "/proc/self/fd/9", held=held)
    for changes in [
        dict(sandbox="../" + fresh[3:]), dict(interface="lo"), dict(network="../../cni-a"), dict(version=2),
        dict(pod=dict(namespace="default", name="a;CNI_PATH=/tmp", uid=a.uid)), dict(config={"log-file": "/etc/owned"}),
        # One sandbox has one Pod, and one namespace has one sandbox.
        dict(sandbox=fresh), dict(sandbox=b.id), dict(pod=dict(namespace="default", name="b", uid=b.uid)),
    ]:
        refuse("lan", request(a, "ADD", **{"sandbox": a.id, **changes}), own)
    refuse("lan", request(a, "DEL", pod=dict(namespace="default", name="a", uid=b.uid)), own)
    refuse("lan", request(a, "DEL", sandbox=b.id), own)
    assert (endpoints("lan"), records("lan")) == before
    # Neither the host nor the other worker can call in the worker's name.
    command = shlex.join(["python3", "/etc/request.py", views["lan"] + "/cni.sock", request(a, "DEL", network=None)])
    for caller in ["", "nsenter -t $(cat /run/init-west) --user --setuid 0 --setgid 0 -- "]:
        if caller:
            get("chmod 711 /run/idr-cni /run/idr-cni/cilium-lan")
        assert "not the worker's root" in get(caller + command)
    get("chmod 700 /run/idr-cni /run/idr-cni/cilium-lan")
    everyone(a, b, c)
with subtest("A repeated addition returns the existing attachment"):
    status, result = ask("lan", request(a, "ADD"), own)
    assert status == 0 and result["ips"][0]["address"] == a.ip + "/32", result
    assert ask("lan", request(a, "CHECK"), own) == (0, None)
    assert (endpoints("lan"), records("lan")) == before
    everyone(a)
with subtest("Requests survive a restart of the broker"):
    burst = [Pod("lan", f"burst{i}") for i in range(6)]
    for pod in burst:
        pod.start()
    eventually("ls /run/idr-cni/cilium-lan/records | wc -l | grep -vx 2")
    get("systemctl restart cilium-lan-broker")
    for pod in burst:
        assert eventually(f"cat /run/{pod.name}.code") == "0", get(f"cat /run/{pod.name}.err")
        pod.id = get(f"cat /run/{pod.name}")
    assert len(records("lan")) == 8 and len(endpoints("lan")) == 8
    get(cri("lan", "stopp " + " ".join(p.id for p in burst)))
    assert (endpoints("lan"), records("lan")) == before
    everyone(a, b, c)
with subtest("An interrupted addition is cleaned up"):
    # The agent holds the request, so that the broker dies in the middle.
    d = Pod("lan", "d")
    get("systemctl kill --signal=STOP cilium-lan")
    d.start()
    eventually("ls /run/idr-cni/cilium-lan/records | wc -l | grep -x 3")
    get("systemctl kill --signal=KILL --kill-whom=all cilium-lan-broker")
    get("systemctl kill --signal=CONT cilium-lan")
    assert eventually("cat /run/d.code") != "0"
    host.wait_for_unit("cilium-lan-broker.service")
    assert (endpoints("lan"), records("lan")) == before
    d.run()
    # A runtime may also repeat an addition whose outcome it never learned.
    repeated = request(d, "ADD", sandbox=fresh, network="cni-0")
    get(inside("lan", "sh -c 'touch /run/netns/cni-0; unshare --net=/run/netns/cni-0 true'"))
    get("systemctl kill --signal=STOP cilium-lan")
    get(f"({inside('lan', shlex.join(['python3', '/etc/request.py', '/run/cilium/cni.sock', repeated, '/run/netns/cni-0']))} || true) >/dev/null 2>&1 &")
    eventually(f"test -e /run/idr-cni/cilium-lan/records/{fresh}-eth0.json")
    get("systemctl kill --signal=KILL --kill-whom=all cilium-lan-broker; systemctl kill --signal=CONT cilium-lan")
    status, result = ask("lan", repeated, "/run/netns/cni-0")
    assert status == 0, result
    broker_log("again after an incomplete attempt")
    assert ask("lan", request(d, "DEL", sandbox=fresh, network="cni-0"), "/run/netns/cni-0") == (0, None)
    get(inside("lan", "umount /run/netns/cni-0"))
    everyone(d)
with subtest("Deletion needs neither the namespace nor the agent"):
    get("systemctl stop cilium-lan")
    get(inside("lan", f"umount -l {d.netns}"))
    get(cri("lan", f"stopp {d.id}"))
    assert records("lan") == before[1]
    assert get("cat /run/idr-cilium/cilium-lan/run/deleteQueue/*.delete") == d.attachment()
    get("systemctl start cilium-lan")
    eventually(agent("lan", "status --brief | grep -x OK"))
    assert endpoints("lan") == before[0]
    # A sandbox that the broker never saw.
    assert ask("lan", request(d, "DEL", sandbox=fresh, network=None)) == (0, None)
    everyone(a, b)
with subtest("A new generation of the worker leaves no orphans"):
    get("systemctl stop worker-west")
    # The broker scans on startup. Losing the registration alone must keep c.
    get("systemctl restart cilium-west-broker")
    metrics = "/run/cilium-west-broker/broker.prom"
    assert "not registered" in get(shlex.join(["python3", "/etc/request.py", views["west"] + "/cni.sock", "{}"]))
    eventually(f"grep -x 'idr_cni_attachments 1' {metrics}")
    assert len(records("west")) == 1
    get("systemctl start worker-west")
    eventually(cri("west", "info") + " | jq -e '.status.conditions[] | select(.type == \"NetworkReady\").status'")
    get(inside("west", "sh -c 'gzip -dc /etc/probe-image | ctr -n k8s.io images import --local -'"))
    e = Pod("west", "e").run()
    eventually("ls /run/idr-cni/cilium-west/records | wc -l | grep -x 1")
    assert endpoints("west") == {f"{e.id}:eth0"}
    everyone(a, b, e)
    serves(a.curl(page(e.ip + ":8080")), "e")
    eventually(f"grep -x 'idr_cni_orphans_removed_total 1' {metrics}")
    eventually("grep 'idr_cni_request_duration_seconds_count{command=\"add\",outcome=\"success\"}' " + metrics)
with subtest("Deleting every Pod leaves the network as it was"):
    for pod in [a, b, e]:
        get(cri(pod.worker, f"stopp {pod.id}"))
    for worker in views:
        assert not endpoints(worker) and not records(worker)
        host.fail(net(worker) + " ip -br link | grep '^lxc'")
        # The broker holds no namespace after its Pod, neither pinned nor open.
        broker = f"/proc/$(systemctl show -p MainPID --value cilium-{worker}-broker)"
        assert f"/run/idr-cni/cilium-{worker}/pins/" not in get(f"cat {broker}/mountinfo")
        eventually(f"stat -Lfc %T {broker}/fd/* > /run/held && ! grep -x nsfs /run/held")
    assert get(uplink) == untouched
