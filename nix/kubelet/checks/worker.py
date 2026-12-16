import json
import shlex
from datetime import timedelta

pki = "/var/lib/fixture"
ctl = f"kubectl --kubeconfig={pki}/admin "
names = ["east", "west"]
ips = {"east": "10.203.0.2", "west": "fd12:3456::3"}
west_endpoint = f"[{ips['west']}]:10250"


def get(cmd):
    return machine.succeed(cmd, timeout=timedelta(seconds=30)).strip()


def put(path, obj):
    get(f"printf %s {shlex.quote(json.dumps(obj))} > {path}")


def issue(name, ca, subject, usage="clientAuth", san=""):
    extensions = "extendedKeyUsage=" + usage
    if san:
        extensions += "\nsubjectAltName=" + san
    get(
        f"cd {pki} && printf %s {shlex.quote(extensions)} > extensions && "
        f"openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes "
        f"-subj '{subject}' -keyout {name}.key -out req && "
        f"openssl x509 -req -in req -CA {ca}.crt -CAkey {ca}.key -days 2 "
        f"-extfile extensions -out {name}.crt"
    )


def control_plane():
    get(f"mkdir -m700 {pki}")
    for ca in ["api-ca", "admin-ca", "west-ca", "node-ca", "serving-ca", "caller-ca"]:
        get(
            f"cd {pki} && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
            f"-nodes -subj /CN={ca} -keyout {ca}.key -out {ca}.crt -days 2"
        )
    get(f"cd {pki} && cat admin-ca.crt node-ca.crt west-ca.crt > clients.crt && openssl genrsa -out sa.key 2048")
    issue("api", "api-ca", "/CN=api", "serverAuth", "DNS:api.test")
    issue("admin", "admin-ca", "/CN=admin/O=system:masters")
    issue("caller", "caller-ca", "/CN=caller")
    issue("denied", "caller-ca", "/CN=denied")
    issue("east", "admin-ca", "/CN=system:node:east.222222222222.mesh")
    issue("west", "west-ca", "/CN=system:node:west.222222222222.mesh/O=system:nodes")
    issue("west-serving", "serving-ca", "/CN=west", "serverAuth", "IP:" + ips["west"])
    put(
        pki + "/admin",
        {
            "kind": "Config",
            "apiVersion": "v1",
            "clusters": [{"name": "api", "cluster": {
                "server": "https://10.203.0.1:6443",
                "tls-server-name": "api.test",
                "certificate-authority": pki + "/api-ca.crt",
            }}],
            "users": [{"name": "admin", "user": {
                "client-certificate": pki + "/admin.crt",
                "client-key": pki + "/admin.key",
            }}],
            "contexts": [{"name": "admin", "context": {"cluster": "api", "user": "admin"}}],
            "current-context": "admin",
        },
    )


def invocation(unit):
    return get(f"systemctl show {unit} -p InvocationID --value")


def switch(name):
    machine.succeed(
        f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test",
        timeout=timedelta(seconds=100),
    )


def pod(name):
    return json.loads(get(ctl + f"get pod {name} -o json"))


def cid(name):
    return pod(name)["status"]["containerStatuses"][0]["containerID"].split("://")[1]


def socket_inode(unit):
    pid = get(f"systemctl show {unit} -p MainPID --value")
    return get(f"stat -c %i /proc/{pid}/root/var/lib/kubelet/device-plugins/kubelet.sock")


def exec_pod(name, command):
    return ctl + f"exec {name} -- {box} " + command


def ready(name):
    get(ctl + f"wait --for=condition=Ready node/{name}.222222222222.mesh --timeout=25s")


def lease(name):
    return ctl + f"get lease -n kube-node-lease {name}.222222222222.mesh -o jsonpath='{{.spec.renewTime}}'"


def serving_serial():
    return get(
        f"openssl s_client -connect {west_endpoint} </dev/null 2>/dev/null "
        "| openssl x509 -noout -serial"
    )


machine.start()
machine.wait_for_unit("multi-user.target")
box = get("readlink -f /etc/fixture-busybox")
paths = json.loads(get("cat /etc/fixture-paths.json"))
client = paths["east"]["certDir"] + "/kubelet-client-current.pem"

with subtest("Local startup before the API and offline images"):
    control_plane()
    get("gzip -dc /etc/fixture-image > /run/image.tar")
    for n in names:
        machine.wait_for_unit(n + "-runtime.service")
        get(f"ctr -a /run/{n}-runtime/ctr.sock -n k8s.io images import --local /run/image.tar")
        machine.wait_for_unit(n + "-kubelet.service", timeout=45)
    get("systemctl start api")
    machine.wait_until_succeeds(ctl + "get --raw=/readyz", timeout=45)
    get(ctl + "create clusterrolebinding caller --clusterrole=system:kubelet-api-admin --user=caller")
    get(ctl + "apply -f /etc/fixture-rbac.json")
    get("systemctl start signer")

with subtest("Automatic node client enrollment and a separate, checked serving CSR"):
    for n in names:
        machine.wait_until_succeeds(ctl + f"get node {n}.222222222222.mesh", timeout=60)
        ready(n)
        node = json.loads(get(ctl + f"get node {n}.222222222222.mesh -o json"))
        assert node["metadata"]["labels"]["test.idr/worker"] == n
        assert node["status"]["allocatable"]["cpu"] == "2"
        if n == "east":
            assert node["status"]["capacity"]["pods"] == "42"
            get("findmnt -n -o FSTYPE -T /srv/east/data/root | grep -x zfs")
        addresses = [a["address"] for a in node["status"]["addresses"] if a["type"] == "InternalIP"]
        assert addresses == ([ips[n], "10.203.0.3"] if n == "west" else [ips[n]]), addresses
        assert socket_inode(n + "-kubelet") == socket_inode(n + "-runtime")
    assert socket_inode("east-kubelet") != socket_inode("west-kubelet")
    assert "system:nodes" in get(f"openssl x509 -in {client} -noout -subject")
    get(f"test {client} -ef /srv/east/data/pki/east.222222222222.mesh/kubelet-client-current.pem")
    machine.fail(f"test -e {paths['west']['certDir']}/kubelet-client-current.pem")
    pending = ctl + """get csr -o json | jq -er '.items[] | select(.spec.signerName=="kubernetes.io/kubelet-serving") | .metadata.name'"""
    machine.wait_until_succeeds(pending, timeout=45)
    csr = get(pending)
    req = json.loads(get(ctl + f"get csr {csr} -o json"))
    assert not req.get("status", {}).get("conditions")
    assert req["spec"]["username"] == "system:node:east.222222222222.mesh"
    text = get(f"echo {req['spec']['request']} | base64 -d | openssl req -noout -verify -text")
    assert "Subject: O=system:nodes, CN=system:node:east.222222222222.mesh" in text
    assert "DNS:east.222222222222.mesh, IP Address:10.203.0.2" in [line.strip() for line in text.splitlines()]
    get(ctl + f"certificate approve {csr}")
    for n in names:
        machine.wait_until_succeeds(ctl + f"get --raw=/api/v1/nodes/{n}.222222222222.mesh/proxy/healthz", timeout=35)
        endpoint = west_endpoint if n == "west" else ips[n] + ":10250"
        curl = f"curl --cacert {pki}/serving-ca.crt -s -o /dev/null -w '%{{http_code}}' https://{endpoint}/pods"
        assert get(curl) == "401"
        assert get(curl + f" --cert {pki}/denied.crt --key {pki}/denied.key") == "403"
        logs = curl.replace("/pods", "/logs/")
        assert get(logs + f" --cert {pki}/caller.crt --key {pki}/caller.key") == "405"

with subtest("Mounted data, logs, exec and matching cgroup hierarchies"):
    put("/run/dns-service.json", {
        "apiVersion": "v1",
        "kind": "Service",
        "metadata": {"name": "worker-dns"},
        "spec": {
            "ipFamilyPolicy": "RequireDualStack",
            "ipFamilies": ["IPv6", "IPv4"],
            "clusterIP": "fd12:96::a",
            "clusterIPs": ["fd12:96::a", "10.96.0.10"],
            "ports": [{"port": 53, "protocol": "UDP"}],
        },
    })
    dns_ips = json.loads(get(ctl + "create -f /run/dns-service.json -o json"))["spec"]["clusterIPs"]
    for n in names:
        put("/run/pod.json", {
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": n},
            "spec": {
                "nodeName": n + ".222222222222.mesh",
                "hostNetwork": True,
                "dnsPolicy": "ClusterFirstWithHostNet",
                "automountServiceAccountToken": False,
                "terminationGracePeriodSeconds": 0,
                "containers": [{
                    "name": "app",
                    "image": "local.test/probe:v1",
                    "imagePullPolicy": "Never",
                    "resources": {"limits": {"cpu": "1", "memory": "32Mi"}},
                    "command": [box, "sh", "-c", f"echo {n}; echo {n} >/data/value; exec {box} sleep 86400"],
                    "volumeMounts": [{"name": "cache", "mountPath": "/data"}],
                }],
                "volumes": [{"name": "cache", "emptyDir": {"medium": "Memory"}}],
            },
        })
        get(ctl + "create -f /run/pod.json")
    for n in names:
        machine.wait_until_succeeds(ctl + f"wait --for=condition=Ready pod/{n} --timeout=5s", timeout=40)
        assert get(ctl + "logs " + n) == n
        assert get(exec_pod(n, "cat /data/value")) == n
        dns = get(exec_pod(n, "cat /etc/resolv.conf"))
        servers = [line.split()[1] for line in dns.splitlines() if line.startswith("nameserver ")]
        assert servers == (dns_ips if n == "west" else dns_ips[1:]), dns
        get(exec_pod(n, "stat -f -c %T /data") + " | grep -x tmpfs")
        pid = get(f"crictl --config=/dev/null --runtime-endpoint=unix:///run/{n}-runtime/ctr.sock inspect {cid(n)} | jq -r .info.pid")
        worker = "workers-east" if n == "east" else "system-west-kubelet"
        cg = get(f"cat /proc/{pid}/cgroup").removeprefix("0::")
        assert f"/{worker}.slice/{worker}-kubepods.slice/" in cg
        parent = cg.split(f"/{worker}-kubepods.slice/")[0]
        required = set(get("cat /sys/fs/cgroup/cgroup.controllers").split())
        visible = set(get(f"cat /sys/fs/cgroup{parent}/cgroup.controllers").split())
        assert required.intersection({"cpu", "cpuset", "memory", "hugetlb", "pids"}) <= visible

with subtest("A declared worker enrolls again by itself after a forced replacement of both node authorities"):
    original = cid("east")
    # As idr-update-certs replaces them with crossCertificates = 0.
    for ca in ["node-ca", "serving-ca"]:
        get(
            f"cd {pki} && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 "
            f"-nodes -subj /CN={ca}-next -keyout {ca}.key -out {ca}.crt -days 2"
        )
    get(f"cd {pki} && cat admin-ca.crt node-ca.crt west-ca.crt > clients.crt")
    get("systemctl stop signer")
    get("systemctl kill --signal=SIGKILL api")
    get("systemctl stop api")
    get("systemctl start api")
    machine.wait_until_succeeds(ctl + "get --raw=/readyz", timeout=45)
    get("systemctl start signer")
    # The deployment of the new bundles. Nothing else happens on the worker.
    machine.succeed("/run/current-system/bin/switch-to-configuration test", timeout=timedelta(seconds=100))
    machine.wait_until_succeeds(f"openssl verify -CAfile {pki}/node-ca.crt {client}", timeout=60)
    fresh = ctl + """get csr -o json | jq -er '.items[] | select(.spec.signerName=="kubernetes.io/kubelet-serving" and .status.conditions == null) | .metadata.name'"""
    machine.wait_until_succeeds(fresh, timeout=45)
    metrics = "/run/east-kubelet-trust/metrics.prom"
    get(f"grep -Fx 'idr_kubelet_certificate_present{{certificate=\"serving\"}} 0' {metrics}")
    get(ctl + f"certificate approve {get(fresh)}")
    ready("east")
    machine.wait_until_succeeds(ctl + "logs east", timeout=45)
    assert get(ctl + "logs east") == "east"
    assert cid("east") == original
    retired = get("ls /srv/east/data/pki/east.222222222222.mesh/retired").split()
    assert {"kubelet-client-current.pem", "kubelet-server-current.pem"} <= set(retired), retired
    # The path unit measured the new certificates as kubelet saved them.
    machine.wait_until_succeeds(f"grep -F 'idr_kubelet_certificate_expiry_seconds{{certificate=\"serving\"}}' {metrics}", timeout=30)
    for kind in ["client", "serving"]:
        get(f"grep -Fx 'idr_kubelet_certificates_set_aside_total{{certificate=\"{kind}\"}} 1' {metrics}")
        get(f"grep -F 'idr_kubelet_certificate_expiry_seconds{{certificate=\"{kind}\"}}' {metrics}")
        get(f"grep -Fx 'idr_kubelet_certificate_present{{certificate=\"{kind}\"}} 1' {metrics}")

with subtest("A storage helper update on east and a new slice limit on west preserve the running Pods"):
    provider = "east-kubelet-storage"
    before = invocation(provider)
    old_command = get(f"systemctl show {provider} -p ExecStart")
    uid = pod("east")["metadata"]["uid"]
    volume = f"/var/lib/kubelet/pods/{uid}/volumes/kubernetes.io~empty-dir/cache"
    get(exec_pod("east", "touch /data/before"))
    west_before = invocation("west-kubelet")
    west_container = cid("west")
    switch("refresh")
    assert get(f"systemctl show {provider} -p ExecStart") != old_command
    assert invocation(provider) == before
    get(exec_pod("east", "touch /data/after"))
    for unit in ["east-kubelet", "east-runtime"]:
        pid = get(f"systemctl show {unit} -p MainPID --value")
        get(f"ls /proc/{pid}/root{volume}/{{before,after}}")
    # Three CPUs from the slice less two reserved in the kubelet settings.
    assert invocation("west-kubelet") != west_before
    west_cpu = ctl + "get node west.222222222222.mesh -o jsonpath='{.status.allocatable.cpu}'"
    machine.wait_until_succeeds(west_cpu + " | grep -Fx 1", timeout=30)
    assert cid("west") == west_container

with subtest("Changing the CRI endpoint or the static CPU reservation requires a drain"):
    east = invocation("east-kubelet")
    cpu = exec_pod("east", "grep Cpus_allowed_list /proc/self/status")
    assigned = get(cpu)
    assert assigned.split()[-1].isdigit(), assigned
    for change in ["move", "reserve"]:
        code, output = machine.execute(
            f"/run/booted-system/specialisation/{change}/bin/switch-to-configuration test 2>&1",
            timeout=timedelta(seconds=60),
        )
        assert code and "idr-service-drain" in output and "east-kubelet" in output, output
        assert invocation("east-kubelet") == east
        assert get(cpu) == assigned
        assert get(exec_pod("east", "cat /data/value")) == "east"

with subtest("Reopen serving files, retain enrolled client keys and recover mounted data"):
    old = serving_serial()
    west = invocation("west-kubelet")
    issue("new", "serving-ca", "/CN=west", "serverAuth", "IP:" + ips["west"])
    get(f"cd {pki} && mv new.key west-serving.key && mv new.crt west-serving.crt")
    machine.wait_until_succeeds(
        f"openssl s_client -connect {west_endpoint} </dev/null 2>/dev/null | openssl x509 -noout -serial | grep -v {old}",
        timeout=75,
    )
    assert invocation("west-kubelet") == west
    assert get(ctl + "logs west") == "west"
    original = cid("east")
    key = get(f"readlink -f {client}")
    get(exec_pod("east", "touch /data/persisted"))
    get(ctl + "delete -f /etc/fixture-rbac.json")
    get("systemctl stop signer")
    get("systemctl kill --signal=SIGKILL api")
    get("systemctl stop api")
    # The old west credential becomes unusable on the next connection.
    issue("west", "node-ca", "/CN=system:node:west.222222222222.mesh/O=system:nodes")
    get(f"cd {pki} && cat admin-ca.crt node-ca.crt > clients.crt")
    get("systemctl stop east-kubelet")
    identity = "/run/east-identity/identity.json"
    saved = json.loads(get("cat " + identity))
    for patch in [{"version": 2}, {"nodeIPs": [ips["west"]]}, {"nodeName": "other.222222222222.mesh"}]:
        put(identity + ".tmp", {**saved, **patch})
        get(f"chmod 600 {identity}.tmp && mv {identity}.tmp {identity}")
        machine.fail("systemctl start east-kubelet")
        get("systemctl stop east-kubelet")
    get("journalctl -u east-kubelet -o cat | grep -F 'does not match persistent kubelet state'")
    machine.fail("test -e /srv/east/data/pki/other.222222222222.mesh")
    put(identity, saved)
    get("systemctl start east-kubelet")
    assert get(f"readlink -f {client}") == key
    get("systemctl start api")
    machine.wait_until_succeeds(ctl + "get --raw=/readyz", timeout=40)
    for n in names:
        observed = get(lease(n))
        machine.wait_until_succeeds(lease(n) + f" | grep -vF '{observed}'", timeout=40)
        ready(n)
    machine.wait_until_succeeds(exec_pod("east", "test -f /data/persisted"), timeout=45)
    assert cid("east") == original and invocation("west-kubelet") == west

with subtest("Token bootstrap and an independent SOPS serving pair"):
    account = "west.222222222222.mesh"
    requester = f"system:serviceaccount:default:{account}"
    get(ctl + f"create serviceaccount {account}")
    get(ctl + f"create clusterrolebinding enroll --clusterrole=system:node-bootstrapper --serviceaccount=default:{account}")
    get(f"umask 077 && {ctl}create token {account} > {pki}/bootstrap.token")
    get("systemctl start signer")
    east = invocation("east-kubelet")
    previous = ""
    for generation in ["first", "second"]:
        switch(generation)
        if generation == "first":
            # The fixture verifies this one request before asking the native
            # signer to sign it. Production approval belongs to enrollment.
            pending = ctl + f"""get csr -o json | jq -er '.items[] | select(.spec.username=="{requester}") | .metadata.name'"""
            machine.wait_until_succeeds(pending, timeout=45)
            # The serving pair comes from SOPS. Only the client certificate is missing.
            metrics = "/run/west-kubelet-trust/metrics.prom"
            get(f"grep -Fx 'idr_kubelet_certificate_present{{certificate=\"client\"}} 0' {metrics}")
            machine.fail(f"grep -F 'idr_kubelet_certificate_present{{certificate=\"serving\"}}' {metrics}")
            csr = get(pending)
            req = json.loads(get(ctl + f"get csr {csr} -o json"))
            assert req["spec"]["signerName"] == "kubernetes.io/kube-apiserver-client-kubelet"
            assert req["spec"]["username"] == requester
            assert req["spec"]["uid"] == get(ctl + f"get sa {account} -o jsonpath='{{.metadata.uid}}'")
            assert not req.get("status", {}).get("conditions")
            text = get(f"echo {req['spec']['request']} | base64 -d | openssl req -noout -verify -text")
            assert f"Subject: O=system:nodes, CN=system:node:{account}" in [line.strip() for line in text.splitlines()]
            assert "Subject Alternative Name" not in text
            get(ctl + f"certificate approve {csr}")
            machine.wait_until_succeeds(f"test -s {paths['west']['certDir']}/kubelet-client-current.pem", timeout=40)
            get(ctl + "delete clusterrolebinding enroll")
            get("systemctl stop signer")
        path = get("cat /etc/fixture-serving")
        target = get(f"readlink -f {path}")
        serial = get(f"openssl x509 -in {path} -noout -serial")
        if previous:
            assert target != previous and serial != old
            assert get(f"openssl x509 -in {previous} -noout -serial") == old
        assert invocation("west-kubelet") != west
        assert invocation("east-kubelet") == east
        machine.wait_until_succeeds(
            f"openssl s_client -connect {west_endpoint} </dev/null 2>/dev/null "
            f"| openssl x509 -noout -serial | grep -Fx {serial}",
            timeout=30,
        )
        previous, old, west = target, serial, invocation("west-kubelet")
    machine.wait_until_succeeds(
        ctl + """get node west.222222222222.mesh -o json | jq -e '[.status.addresses[] | select(.type=="InternalIP").address] == ["fd12:3456::3"]'""",
        timeout=40,
    )
    machine.wait_until_succeeds(west_cpu + " | grep -Fx 2", timeout=30)
    get(ctl + "delete pods --all --timeout=20s")

with subtest("Do not advertise defaults for a skipped or unsafe budget"):
    get("systemctl stop east-kubelet")
    get("mv /run/east-budget /run/real && ln -s /run/real /run/east-budget")
    machine.fail("systemctl start east-kubelet")
    get("journalctl -u east-kubelet -o cat | grep -F 'real budget directory'")
    get("systemctl stop east-kubelet && unlink /run/east-budget && mv /run/real /run/east-budget")
    put("/run/east-budget/override.conf", {
        "apiVersion": "kubelet.config.k8s.io/v1beta1", "kind": "KubeletConfiguration",
        "systemReserved": {"cpu": "3"},
    })
    machine.fail("systemctl start east-kubelet")
    get("journalctl -u east-kubelet -o cat | grep -F 'static CPU reservations'")
    get("rm /run/east-budget/override.conf && systemctl restart east-kubelet")

with subtest("Refuse to garbage collect a directory containing unrelated data"):
    marker = paths["west"]["podLogsDir"] + "/must-preserve"
    get("systemctl stop west-kubelet && touch " + marker)
    machine.fail("systemctl start west-kubelet")
    get("test -f " + marker)
    get("journalctl -u west-kubelet -o cat | grep -F 'dedicated Pod log'")
    get("rm " + marker)
    get("systemctl restart west-kubelet")

with subtest("A fixed name must still own the existing Pod tree"):
    get("systemctl stop east-kubelet")
    get("crictl --config=/dev/null --runtime-endpoint=unix:///run/east-runtime/ctr.sock rmp -af")
    switch("fixed")
    directory = "/srv/east/data/pki/east.222222222222.mesh"
    get("systemctl stop east-kubelet")
    get(f"mv {directory} {directory}.other")
    machine.fail("systemctl start east-kubelet")
    get("systemctl stop east-kubelet")
    machine.fail(f"test -e {directory}")
    get(f"mv {directory}.other {directory} && systemctl start east-kubelet")
    assert get("readlink -f /var/lib/idr-kubelet/east-kubelet/pki/east.222222222222.mesh/kubelet-client-current.pem") == key

with subtest("A changed CPU manager policy starts afresh once no Pods remain"):
    checkpoint = "/srv/east/data/root/cpu_manager_state"

    def wait_policy(name):
        # The Node can still report Ready from the previous kubelet.
        machine.wait_until_succeeds(f"""jq -e '.policyName == "{name}"' {checkpoint}""", timeout=timedelta(seconds=30))

    wait_policy("static")
    get("systemctl stop east-kubelet")
    switch("policy")
    get("systemctl start east-kubelet")
    ready("east")
    wait_policy("none")
