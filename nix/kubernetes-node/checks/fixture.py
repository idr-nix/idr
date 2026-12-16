import ipaddress
import json
import shlex
from datetime import timedelta

pki = "/var/lib/pki"
ctl = "ip netns exec idr-mesh-api kubectl --kubeconfig=/etc/admin"
timeout = timedelta(seconds=180)


def issue(file, subject, sans=""):
    usage = "clientAuth" if not sans else f"serverAuth -addext subjectAltName={sans}"
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {file}.key -out {file}.crt -CA ca.crt -CAkey ca.key -addext extendedKeyUsage={usage}"
    )


def deploy(machine, label):
    fqdn = f"{label}.bbbbbbbbbbbb.mesh"
    issue("worker", f"/CN=system:node:{fqdn}/O=system:nodes")
    issue("serving", f"/CN={fqdn}", f"DNS:{fqdn}")
    issue("agent", f"/CN=agent-{label}")
    archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt worker.* serving.* agent.* | base64 -w0")
    # As IDR file secrets: group-readable, the groups set by tmpfiles. Kubelet
    # of an isolated worker reads them as the worker's root.
    machine.succeed(
        f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki} && cd {pki} "
        f"&& chmod 0440 worker.* serving.* && systemd-tmpfiles --create --prefix={pki}"
    )
    return fqdn


def copy_worker(number):
    # QEMU and its NixOS closure are identical, only the NIC and empty
    # disk differ. The hardware gets an address from the control VM.
    machine = create_machine(
        worker_vm + f" -device virtio-net-pci,netdev=fabric,mac=52:54:00:01:02:{number:02x}"
        ' -netdev vde,id=fabric,sock="$QEMU_VDE_SOCKET_1"',
        name=f"worker{number}",
    )
    machines_qemu.append(machine)
    machine.start()
    return machine


def trust(machine):
    archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt client-ca.crt serving-ca.crt | base64 -w0")
    machine.succeed(f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki}")


def binding(machine):
    path = "/var/lib/idr-kubernetes-node/worker/enrollment/binding.json"
    machine.wait_until_succeeds(f"test -s {path}", timeout=timeout)
    return json.loads(machine.succeed(f"cat {path}"))


def by_family(addresses):
    return {ipaddress.ip_address(ip).version: ip for ip in addresses}


def registration(owner):
    name = owner["nodeName"]
    cm = json.loads(api(f"get cm -n idr-enrollment workers.node.{name} -o json"))
    record = json.loads(cm["data"]["worker.json"])
    assert record["version"] == 2 and record["state"] == "active"
    for field in ["cluster", "nodeName", "nodeUID", "publicKey"]:
        assert record[field] == owner[field]
    return by_family(record["nodeIPs"])


def api(command):
    return alpha.succeed(f"{ctl} {command}").strip()


def create(resource):
    return alpha.succeed(f"echo {shlex.quote(json.dumps(resource))} | {ctl} create -f -")


def pod(name, node, **security_context):
    args = [box, "sleep", "86400"] if name == "client" else [
        box, "sh", "-c", f"echo {node} > /index.html && exec {box} httpd -f -p 8080 -h /"
    ]
    tolerations = []
    if name == "server" and not physical:
        tolerations = [dict(key="idr.io/worker-starting", operator="Exists", effect="NoSchedule")]
    create(dict(
        apiVersion="v1", kind="Pod", metadata=dict(name=name, labels=dict(app=name)),
        spec=dict(
            nodeName=node, automountServiceAccountToken=False, dnsPolicy="Default",
            tolerations=tolerations,
            # The client runs in a user namespace of its own inside the worker's.
            hostUsers=name != "client",
            securityContext=security_context,
            terminationGracePeriodSeconds=0,
            containers=[dict(
                name="app", image="local.test/probe:v1", imagePullPolicy="Never", command=args,
                volumeMounts=[
                    dict(name="data", mountPath="/data"),
                    dict(name="data", mountPath="/sub", subPath="sub"),
                ],
            )],
            volumes=[dict(name="data", emptyDir={})],
        )
    ))


def expose(node):
    ips = json.loads(api("get pod server -o json"))["status"]["podIPs"]
    families = ["IPv4"] if physical else ["IPv4", "IPv6"]
    vips = ["10.96.0.42"] if physical else ["10.96.0.42", "fd44::42"]
    create(dict(
        apiVersion="v1", kind="Service", metadata=dict(name="web"),
        spec=dict(type="NodePort", clusterIP=vips[0], clusterIPs=vips, ipFamilies=families,
                  ipFamilyPolicy="SingleStack" if physical else "RequireDualStack",
                  ports=[dict(name="http", port=80, targetPort=8080, nodePort=31080)])
    ))
    backend = by_family(ip["ip"] for ip in ips)
    assert len(backend) == len(families)
    for version, address in backend.items():
        family = f"IPv{version}"
        create(dict(
            apiVersion="discovery.k8s.io/v1", kind="EndpointSlice",
            metadata=dict(name=f"web-{family.lower()}", labels={"kubernetes.io/service-name": "web"}),
            addressType=family, ports=[dict(name="http", port=8080, protocol="TCP")],
            endpoints=[dict(addresses=[address], nodeName=node, conditions=dict(ready=True))]
        ))
    return [(ip["ip"], 8080) for ip in ips] + [(vip, 80) for vip in vips]


def fetch(ip, port):
    host = f"[{ip}]" if ":" in ip else ip
    return f"{ctl} exec client -- {box} wget -T 3 -qO- http://{host}:{port}/"


def binary(quantity):
    units = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30}
    return int(quantity[:-2]) * units[quantity[-2:]] if quantity[-2:] in units else int(quantity)


def stored(name, image, pull="Never", host_users=True):
    create(dict(
        apiVersion="v1", kind="Pod", metadata=dict(name=name),
        spec=dict(
            nodeName=nodes[0], runtimeClassName="nix", automountServiceAccountToken=False,
            dnsPolicy="Default", terminationGracePeriodSeconds=0, hostUsers=host_users,
            containers=[dict(name="app", image=image, imagePullPolicy=pull, command=[box, "sleep", "86400"])],
        )
    ))


alpha.start()
if follower is not None:
    follower.start()
if physical:
    for worker in workers:
        worker.start()
else:
    workers = [copy_worker(1), copy_worker(2)]
alpha.wait_for_unit("idr-etcd-rbac-main.service")
alpha.succeed(f"install -d -m711 {pki}; cd {pki}; openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out sa.key && openssl pkey -in sa.key -pubout -out sa.pub")
for ca in (["ca"] if follower is not None else ["ca", "client-ca", "serving-ca"]):
    alpha.succeed(
        f"cd {pki}; openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={ca} -addext basicConstraints=critical,CA:TRUE -keyout {ca}.key -out {ca}.crt"
    )
if follower is not None:
    alpha.succeed(f"cd {pki}; cp /etc/first-client.crt client-ca.crt; cp /etc/first-serving.crt serving-ca.crt")
alpha.succeed(f"cd {pki}; cat ca.crt client-ca.crt > clients.pem")
issue("api", "/CN=api", "DNS:aaaaaaaaaaaa.mesh,IP:127.0.0.1")
issue("admin", "/CN=admin/O=system:masters")
issue("caller", "/CN=caller")
if follower is not None:
    issue("signer", "/CN=system:kube-controller-manager")
    archive = alpha.succeed(f"cd {pki}; tar cf - ca.crt api.* sa.* caller.* signer.* | base64 -w0")
    follower.succeed(f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki}")
    for control in [alpha, follower]:
        control.succeed(f"cd {pki}; chmod 0440 api.* caller.* signer.* sa.key; systemd-tmpfiles --create --prefix={pki}")
    follower.succeed("systemctl start --no-block api signer")
    follower.wait_until_succeeds("systemctl is-active api", timeout=timeout)
alpha.succeed("systemctl start api")
alpha.wait_until_succeeds(f"{ctl} get --raw=/readyz", timeout=timeout)
api("create -f /etc/crds/")
api("create clusterrolebinding callers --clusterrole=system:kubelet-api-admin --user=caller")
create(dict(
    apiVersion="rbac.authorization.k8s.io/v1", kind="ClusterRole", metadata=dict(name="cilium"),
    rules=[
        dict(apiGroups=["", "networking.k8s.io", "discovery.k8s.io", "apiextensions.k8s.io"],
             resources=["namespaces", "pods", "nodes", "services", "endpoints", "endpointslices",
                        "networkpolicies", "customresourcedefinitions"], verbs=["get", "list", "watch"]),
        dict(apiGroups=["cilium.io"], resources=["*"], verbs=["*"]),
        dict(apiGroups=[""], resources=["configmaps"], resourceNames=["cilium-config"], verbs=["get", "list", "watch"]),
        dict(apiGroups=[""], resources=["events"], verbs=["create", "patch"]),
    ],
))
if physical:
    api("create clusterrolebinding agents --clusterrole=cilium --user=agent-east --user=agent-west")
    nodes = [deploy(machine, label) for machine, label in zip(workers, ["east", "west"], strict=True)]
else:
    if follower is None:
        issue("signer", "/CN=system:kube-controller-manager")
    for user in ["registrar", "approver", "maintenance"]:
        issue(user, f"/CN={user}")
        if user != "approver":
            issue(f"{user}-server", f"/CN={user}", "DNS:eeeeeeeeeeee.mesh")
    alpha.succeed(f"cd {pki}; chmod 0440 registrar* maintenance* approver*; systemd-tmpfiles --create --prefix={pki}")
    for resource in ["new/namespace", "new/registry", "grants"]:
        api(f"create -f /etc/enrollment/{resource}.json")
    api("create -f /etc/bootstrap.json")
    alpha.succeed("systemctl start signer approver registrar maintenance")
    for worker in workers:
        trust(worker)
    assert len({worker.succeed("readlink /run/current-system") for worker in workers}) == 1
    for worker in workers:
        worker.wait_until_succeeds(f"test -r {identity}", timeout=timeout)
    nodes = [json.loads(worker.succeed(f"cat {identity}"))["nodeName"] for worker in workers]
    assert nodes[0] != nodes[1]

with subtest("Two authenticated workers register through the mesh"):
    for i, (machine, name) in enumerate(zip(workers, nodes, strict=True), 2):
        machine.wait_for_unit("worker.service", timeout=timeout)
        node = json.loads(machine.succeed(f"cat {identity}"))
        assert node["nodeName"] == name
        machine.succeed(f"test $(stat -c %u:%a {identity}) = 0:600")
        alpha.wait_until_succeeds(f"{ctl} get node {name}", timeout=timeout)
        addresses = json.loads(api(f"get node {name} -o json"))["status"]["addresses"]
        assert node["nodeIPs"] == [a["address"] for a in addresses if a["type"] == "InternalIP"]
        assert name in [a["address"] for a in addresses if a["type"] == "Hostname"]
        if physical:
            assert node["nodeIPs"] == [f"192.168.1.{i}"]
            machine.succeed("ip netns exec physical ss -lnt | grep 127.0.0.1:10250")
            alpha.fail(f"curl -ksS --connect-timeout 2 https://192.168.1.{i}:10250/healthz")
        else:
            ips = by_family(node["nodeIPs"])
            assert ipaddress.ip_address(ips[4]) in ipaddress.ip_network(pool)
            machine.succeed(f"ip -n idr-mesh-worker -6 addr show dev idr-mesh | grep {ips[6]}/128")
        cidrs = [f"10.61.{i}.0/24"] + ([] if physical else [f"fd63:{i}::/112"])
        patch = shlex.quote(json.dumps(dict(spec=dict(podCIDR=cidrs[0], podCIDRs=cidrs))))
        api(f"patch node {name} --type=merge -p {patch}")
