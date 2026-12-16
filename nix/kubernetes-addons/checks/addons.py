import json
from datetime import timedelta

pki = "/var/lib/pki"
ctl = "kubectl --kubeconfig=/etc/admin"
cri = f"crictl --config=/dev/null --runtime-endpoint=unix://{socket}"
timeout = timedelta(seconds=100)
workloads = ["deploy/cilium-operator", "deploy/coredns", "ds/node-local-dns"]


def issue(file, subject, sans=""):
    usage = "clientAuth" if not sans else f"serverAuth -addext subjectAltName={sans}"
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {file}.key -out {file}.crt -CA ca.crt -CAkey ca.key -addext extendedKeyUsage={usage}"
    )


def api(command):
    return alpha.succeed(f"{ctl} {command}").strip()


def lookup(name, ip, server=""):
    beta.wait_until_succeeds(
        f"{cri} exec --sync {client} {box} nslookup {name} {server} | grep -Fx 'Address: {ip}'", timeout=timeout
    )


def start_update(workload, selector):
    api(f"set image -n idr-addons {workload} coredns={next_image}")
    alpha.wait_until_succeeds(
        f"{ctl} get pods {selector} -o jsonpath='{{.items[*].status.containerStatuses[*].state.waiting.reason}}' | grep ErrImageNeverPull",
        timeout=timeout,
    )


def eviction(pod):
    path = f"/api/v1/namespaces/idr-addons/pods/{pod}/eviction"
    body = {"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"namespace": "idr-addons", "name": pod}}
    return f"echo '{json.dumps(body)}' | {ctl} create --raw {path} -f - 2>&1"


def isolated(selector, expected=True):
    names = api(f"get pod -n idr-addons -l {selector} -o jsonpath='{{.items[*].metadata.name}}'").split()
    assert names, selector
    # The runtime reports PIDs in the worker's own PID namespace.
    kubelet = beta.succeed("systemctl show -P MainPID pool-kubelet").strip()
    for name in names:
        i = beta.succeed(f"{cri} ps -q --label io.kubernetes.pod.name={name}").strip()
        pid = beta.succeed(f"{cri} inspect --output go-template --template '{{{{.info.pid}}}}' {i}").strip()
        pod = beta.succeed(f"nsenter --all --target {kubelet} {box} readlink /proc/{pid}/ns/user")
        own = pod != beta.succeed(f"readlink /proc/{kubelet}/ns/user")
        assert own == expected, f"{name} has {'its own' if own else 'the worker'} user namespace"


start_all()
with subtest("Reach the same API over worker management and the Kubernetes Service"):
    alpha.wait_for_unit("idr-etcd-rbac-main.service")
    alpha.succeed(
        f"install -d -m711 {pki}; cd {pki}; openssl genrsa -out sa.key 2048 && "
        "openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        "-subj /CN=ca -addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.crt"
    )
    issue("api", "/CN=api", "DNS:aaaaaaaaaaaa.mesh,IP:127.0.0.1,IP:10.96.0.1,DNS:kubernetes.default.svc")
    issue("admin", "/CN=admin/O=system:masters")
    issue("publisher", "/CN=publisher")
    issue("manager", "/CN=system:kube-controller-manager")
    issue("scheduler", "/CN=system:kube-scheduler")
    node = "east.bbbbbbbbbbbb.mesh"
    issue("worker", f"/CN=system:node:{node}/O=system:nodes")
    issue("serving", f"/CN={node}", f"DNS:{node}")
    issue("agent", "/CN=agent")
    archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt worker.* serving.* agent.* | base64 -w0")
    # As IDR file secrets: group-readable, the groups set by tmpfiles. Kubelet
    # of an isolated worker reads them as the worker's root.
    beta.succeed(
        f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki} "
        f"&& chmod 0440 {pki}/worker.* {pki}/serving.* && systemd-tmpfiles --create --prefix={pki}"
    )
    alpha.succeed("systemctl start api")
    alpha.wait_until_succeeds(f"{ctl} get --raw=/readyz", timeout=timeout)
    alpha.succeed("systemctl start manager scheduler")

with subtest("Bootstrap CRDs, grants and offline workloads in order"):
    api("apply -f /etc/addons/isolation.json")
    trial = "run trial --image=trial --restart=Never --dry-run=server -o jsonpath='{.spec.hostUsers}'"
    alpha.wait_until_succeeds(f'test "$({ctl} {trial})" = false', timeout=timeout)
    api("apply --server-side -f /etc/addons/waves/1/")
    api("wait --for=condition=Established crd --all --timeout=45s")
    api("apply --server-side -f /etc/addons/waves/2/")
    api("apply --server-side -f /etc/addons/waves/3/")
    api("create -f /etc/bootstrap/new/shop")
    api("apply --server-side -f /etc/bootstrap/admission")
    api("apply --server-side -f /etc/bootstrap/access")
    alpha.fail(f"{ctl} auth can-i create crd --as=publisher")
    api("wait -n shop serviceaccount/default --for=create --timeout=60s")
    alpha.succeed("/etc/publish")
    # The worker becomes eligible from its own state, before any add-on runs.
    api(f"wait node/{node} --for=create --timeout=100s")
    api(f"wait node/{node} --for=condition=Ready --timeout=100s")
    beta.wait_until_succeeds(ready, timeout=timeout)
    assert api(f"get node {node} -o jsonpath='{{.status.runtimeHandlers[?(@.name==\"\")].features.userNamespaces}}'") == "true"
    assert api("get pod -n idr-addons -o jsonpath='{.items[*].status.phase}'").split() == ["Pending"] * 5
    api(f"label node {node} {eligible}")
    for workload in workloads:
        api(f"rollout status -n idr-addons {workload} --timeout=120s")
    for selector in ["io.cilium/app=operator", "k8s-app=kube-dns", "k8s-app=node-local-dns"]:
        isolated(selector)
    assert api("get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}'") == "192.168.1.1"
    operators = api("get pod -n idr-addons -l io.cilium/app=operator -o jsonpath='{.items[*].metadata.name}'").split()
    assert len(operators) == 2
    lease = "get lease -n idr-addons cilium-operator-resource-lock -o jsonpath='{.spec.holderIdentity}'"
    alpha.wait_until_succeeds(f"{ctl} {lease} | grep ^cilium-operator-", timeout=timeout)
    operator = api(lease).rsplit("-", 1)[0]
    assert operator in operators
    alpha.wait_until_succeeds(
        f"{ctl} get ciliumendpoint -n idr-addons {operator} -o jsonpath='{{.status.identity.id}}' | grep -E '^[0-9]+$'",
        timeout=timeout,
    )
    api("run client --image=local.test/probe:v1 --image-pull-policy=Never --restart=Never")
    api("wait --for=condition=Ready pod/client --timeout=60s")
    client = beta.succeed(f"{cri} ps --name client -q").strip()
    assert client
    beta.succeed(f"{cri} exec --sync {client} {box} cat /etc/resolv.conf | grep 'nameserver 10.96.0.11'")

with subtest("The agent publishes the endpoint of a Pod in a declared namespace and nothing else there"):
    api("wait -n shop pod/orders --for=condition=Ready --timeout=60s")
    identity = "get ciliumendpoint -n shop orders -o jsonpath='{.metadata.uid} {.status.identity.id}'"
    alpha.wait_until_succeeds(f"{ctl} {identity} | grep -E ' [0-9]+$'", timeout=timeout)
    endpoint = api(identity)
    # The extra group passes RBAC, so that only admission can refuse.
    refused = alpha.fail(f"{ctl} create configmap agent -n shop --as=agent --as-group=system:masters 2>&1")
    assert "Only declared writers" in refused, refused

with subtest("Both CoreDNS replicas and the old cache serve while the new image is absent"):
    orders = "orders.shop.svc.cluster.local"
    replacement = "10.96.0.42"
    lookup("kubernetes.default.svc.cluster.local", "10.96.0.1")
    lookup(orders, "10.96.0.41")
    caches = "-n idr-addons -l k8s-app=node-local-dns"
    old = api(f"get pod {caches} -o name")
    assert old.startswith("pod/")
    start_update("ds/node-local-dns", caches)
    new, = set(api(f"get pod {caches} -o name").split()) - {old}
    dns = "-n idr-addons -l k8s-app=kube-dns"
    originals = api(f"get pod {dns} -o name").split()
    assert len(originals) == 2
    start_update("deploy/coredns", dns)
    alpha.succeed("/etc/withdraw")
    alpha.fail(f"{ctl} get svc -n shop orders")
    alpha.succeed("/etc/replace")
    assert api(identity) == endpoint
    lookup(orders, replacement)
    assert api(f"get {old} -n idr-addons -o jsonpath='{{.status.containerStatuses[0].ready}}'") == "true"
    assert api(f"get {new} -n idr-addons -o jsonpath='{{.status.containerStatuses[0].state.waiting.reason}}'") == "ErrImageNeverPull"
    for pod in originals:
        assert api(f"get {pod} -n idr-addons -o jsonpath='{{.metadata.deletionTimestamp}}{{.status.containerStatuses[0].ready}}'") == "true"

with subtest("The offline worker switch completes the surge and the same client keeps DNS"):
    control = f"{cri} exec --sync {client} {box}"
    probe = f"{cri} exec --sync --timeout=250 {client} /bin/query-dns {orders}. {replacement}"
    beta.succeed(f"{probe} </dev/null >/run/queries 2>&1 &")
    beta.wait_until_succeeds(f"{control} test -e /started || (cat /run/queries && false)", timeout=timedelta(seconds=15))
    beta.succeed("/run/booted-system/specialisation/next/bin/switch-to-configuration test", timeout=timeout)
    api(f"wait -n idr-addons --for=condition=Ready {new} --timeout=80s")
    api(f"wait -n idr-addons --for=delete {old} --timeout=60s")
    beta.succeed(f"{control} touch /stop")
    counts = beta.wait_until_succeeds("test -s /run/queries && cat /run/queries", timeout=timedelta(seconds=10))
    total, failed = map(int, counts.split())
    print(f"DNS cache handover had {failed} failures in {total} queries (wrong answer or no reply within 1 s)", flush=True)
    assert total >= 20 and failed == 0
    assert api(f"get pod {caches} -o name") == new
    assert api(f"get {new} -n idr-addons -o jsonpath='{{.spec.containers[0].image}}'") == next_image
    lookup(orders, replacement)
    api("rollout status -n idr-addons deploy/coredns --timeout=60s")
    api(f"wait -n idr-addons --for=delete {' '.join(originals)} --timeout=60s")
    assert api(f"get pod {dns} -o jsonpath='{{.items[*].spec.containers[0].image}}'").split() == [next_image] * 2

with subtest("Maintenance excludes replacements without taking DNS from the running client"):
    api(f"taint node {node} idr.io/worker-maintenance=test:NoSchedule")
    # Trigger reconciliation of the unchanged revision under the maintenance taint.
    api("annotate -n idr-addons ds/node-local-dns test.idr.io/handoff=true")
    api("wait -n idr-addons ds/node-local-dns --for=jsonpath='{.status.numberMisscheduled}'=1 --timeout=30s")
    assert api(f"get pod {caches} -o name") == new
    lookup(orders, replacement)
    # No worker can take a replacement. The budget must protect the last replica.
    budget = "wait -n idr-addons pdb/coredns --for=jsonpath='{.status.disruptionsAllowed}'=1 --timeout=30s"
    api(budget)
    first, second = api(f"get pod {dns} -o jsonpath='{{.items[*].metadata.name}}'").split()
    alpha.succeed(eviction(first))
    api(f"wait -n idr-addons --for=delete pod/{first} --timeout=30s")
    refused = alpha.fail(eviction(second))
    assert "disruption budget" in refused, refused
    lookup(orders, replacement, "10.96.0.10")

    # With one replica every scrape sees the same counters.
    def requests():
        lines = beta.succeed(
            f"{control} wget -q -T 3 -O - http://10.96.0.10:9153/metrics "
            "| grep '^coredns_dns_requests_total{.*type=\"A\"'"
        )
        return sum(float(line.split()[-1]) for line in lines.splitlines())

    burst = 20
    before = requests()
    beta.succeed(f"{probe} 10.96.0.10 {burst}")
    direct = requests()
    beta.succeed(f"{probe} 10.96.0.11 {burst}")
    cached = requests()
    print(f"CoreDNS received {direct - before:g} requests for {burst} direct queries and "
          f"{cached - direct:g} for {burst} cached queries", flush=True)
    assert direct - before >= burst and 0 <= cached - direct < burst
    api("delete pod client --now")
    api(f"delete -n idr-addons {new} --wait")
    assert not api(f"get pod {caches} -o name")
    api(f"taint node {node} idr.io/worker-maintenance-")
    api("wait -n idr-addons ds/node-local-dns --for=jsonpath='{.status.numberReady}'=1 --timeout=60s")
    api(budget)

with subtest("Revoke and restore the last preissued agent on the same binding"):
    binding = "get clusterrolebinding cilium -o jsonpath='{.metadata.uid}'"
    uid = api(binding)
    assert uid
    access = ["get nodes", "get configmap/cilium-config -n idr-addons"]
    for action in access:
        api(f"auth can-i {action} --as=agent")
    api("apply --server-side -f /etc/enrolled.json")
    assert api(binding) == uid
    for action in access:
        alpha.wait_until_succeeds(f'test "$({ctl} auth can-i {action} --as=agent)" = no', timeout=timeout)
    api("apply --server-side -f /etc/addons/waves/2/")
    assert api(binding) == uid
    for action in access:
        alpha.wait_until_succeeds(f"{ctl} auth can-i {action} --as=agent", timeout=timeout)

with subtest("Overrides that need the worker's user namespace bring their own exceptions"):
    api("create serviceaccount -n idr-addons cache")
    override = "apply --server-side --force-conflicts -f /etc/overridden"
    # Even the refused apply can restore CoreDNS to its original image.
    replaced = api("get pod -n idr-addons -o name").replace("\n", " ")
    refused = alpha.fail(f"{ctl} {override}/waves/3/ 2>&1")
    assert refused.count("IDR Pod isolation requires") == 2, refused
    api("apply -f /etc/overridden/isolation.json")
    alpha.wait_until_succeeds(f"{ctl} {override}/waves/3/ --dry-run=server", timeout=timeout)
    for wave in [1, 2, 3]:
        api(f"{override}/waves/{wave}/")
    for workload in workloads:
        api(f"rollout status -n idr-addons {workload} --timeout=120s")
    api(f"wait -n idr-addons --for=delete {replaced} --timeout=60s")
    isolated("io.cilium/app=operator", False)
    isolated("k8s-app=node-local-dns", False)
    isolated("k8s-app=kube-dns")
    # On the host network, a Pod sees the Node name as its hostname.
    alpha.wait_until_succeeds(f"{ctl} {lease} | grep ^{node}-", timeout=timeout)

with subtest("A retired cache leaves its address to CoreDNS for a running client"):
    api("run client --image=local.test/probe:v1 --image-pull-policy=Never --restart=Never")
    api("wait --for=condition=Ready pod/client --timeout=60s")
    client = beta.succeed(f"{cri} ps --name client -q").strip()
    beta.succeed(f"{cri} exec --sync {client} {box} cat /etc/resolv.conf | grep 'nameserver 10.96.0.11'")
    service = "get svc -n idr-addons node-local-dns -o jsonpath='{.metadata.uid}'"
    uid = api(service)
    retiring = api(f"get pod {caches} -o name").replace("\n", " ")
    assert retiring
    for wave in [1, 2, 3]:
        api(f"apply --server-side --force-conflicts -f /etc/retired/waves/{wave}/")
    # Bootstrap deletes what the declaration no longer has after the waves.
    api("delete -n idr-addons daemonset/node-local-dns configmap/node-local-dns")
    api(f"wait -n idr-addons --for=delete {retiring} --timeout=60s")
    assert not api(f"get pod {caches} -o name")
    assert api(service) == uid
    lookup(orders, replacement)

with subtest("An unreachable worker loses both CoreDNS replicas and the operator before ordinary Pods"):
    # The controller suspends evictions if every Node is down. A second
    # Node reports Ready but has no room for the replacements.
    standby = {"apiVersion": "v1", "kind": "Node", "metadata": {"name": "standby"},
               "spec": {"unschedulable": True}, "status": {"conditions": [{"type": "Ready", "status": "True"}]}}
    beta.succeed("systemctl stop pool-kubelet")
    alpha.succeed(f"echo '{json.dumps(standby)}' | {ctl} create -f -")
    lost = {"status": {"conditions": [{"type": "Ready", "status": "Unknown"}]}}
    api(f"patch node {node} --subresource=status -p '{json.dumps(lost)}'")
    alpha.wait_until_succeeds(
        f"{ctl} get pods -n idr-addons -o json | jq -e "
        "'[.items[] | select(.metadata.deletionTimestamp == null)] | length == 3 and all(.spec.nodeName == null)'",
        timeout=timedelta(seconds=50),
    )
    assert not api("get pod client -o jsonpath='{.metadata.deletionTimestamp}'")
    beta.succeed("systemctl start pool-kubelet")
    api("rollout status -n idr-addons deploy/coredns --timeout=60s")
    lookup(orders, replacement)
