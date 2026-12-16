import ipaddress
import shlex
import time
from datetime import timedelta

pki = "/var/lib/pki"
ctl = "ip netns exec idr-mesh-api kubectl --kubeconfig=/etc/admin"
node = "east.bbbbbbbbbbbb.mesh"
long = timedelta(seconds=180)
short = timedelta(seconds=40)


def issue(file, subject, sans=""):
    usage = "clientAuth" if not sans else f"serverAuth -addext subjectAltName={sans}"
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {file}.key -out {file}.crt -CA ca.crt -CAkey ca.key -addext extendedKeyUsage={usage}"
    )


def api(command):
    return alpha.succeed(f"{ctl} {command}").strip()


def create(resource, verb="create"):
    return alpha.succeed(f"echo {shlex.quote(json.dumps(resource))} | {ctl} {verb} -f -")


def get(what):
    return json.loads(api(f"get {what} -o json"))


def condition(pod, kind):
    found = [c for c in get(f"pod {pod}")["status"].get("conditions", []) if c["type"] == kind]
    return found[0] if found else dict(status="", reason="", message="{}")


def state(pod="media"):
    return json.loads(condition(pod, "idr.io/pod-mesh-state")["message"] or "{}")


def until(predicate, seconds=40):
    end = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < end, state()
        time.sleep(1)


def sh(pod, command, container="app"):
    return f"{ctl} exec {pod} -c {container} -- {box} sh -c {shlex.quote(command)}"


def container(pod="media", name="app"):
    return [c["containerID"] for c in get(f"pod {pod}")["status"]["containerStatuses"] if c["name"] == name][0]


def attachments():
    return beta.succeed("ls /run/idr-mesh-attachments/views").split()


restricted = dict(
    runAsUser=1000, allowPrivilegeEscalation=False, capabilities=dict(drop=["ALL"]),
)


def media(name, uid, revision="r1"):
    # What the binding's admission policies make of a Deployment's Pod.
    mounts = [
        dict(name="tmp", mountPath="/tmp"),
        dict(name="idr-mesh", mountPath="/run/idr-mesh", readOnly=True),
        dict(name="idr-mesh-turn", mountPath="/run/turn", readOnly=True),
        dict(name="sip", mountPath="/run/sip", readOnly=True),
    ]
    driver = dict(driver="mesh.idr.io", readOnly=True)
    return dict(
        apiVersion="v1", kind="Pod",
        metadata=dict(name=name, annotations={"idr.io/pod-mesh": f"default.voice/{uid}/{revision}"}),
        spec=dict(
            nodeName=node, serviceAccountName="voice", automountServiceAccountToken=False,
            terminationGracePeriodSeconds=1,
            readinessGates=[dict(conditionType="idr.io/pod-mesh")],
            dnsPolicy="None",
            dnsConfig=dict(nameservers=["127.0.0.53"], searches=["default.svc.cluster.local"], options=[dict(name="ndots", value="2")]),
            volumes=[
                dict(name="tmp", emptyDir={}),
                dict(name="idr-mesh", csi=driver | dict(volumeAttributes=dict(view="mesh"))),
                dict(name="idr-mesh-turn", csi=driver | dict(volumeAttributes=dict(credential="turn"))),
                dict(name="sip", secret=dict(secretName="sip")),
            ],
            containers=[
                dict(name="app", image="local.test/probe:v1", imagePullPolicy="Never", command=["/bin/application"],
                     securityContext=restricted, volumeMounts=mounts),
                dict(name="helper", image="local.test/probe:v1", imagePullPolicy="Never", securityContext=restricted,
                     command=[box, "sh", "-c", "trap exit TERM; sleep 86400 & wait"]),
            ],
        ),
    )


grants = dict(
    turn=dict(containers=["app"], mountPath="/run/turn"),
    sip=dict(containers=["app"], mountPath="/run/sip"),
)


def approve(generation, account="voice", **changes):
    binding = get(f"podmeshbinding default.{account}")
    approval = dict(
        generation=binding["metadata"]["generation"], revision="r1", templateGeneration=generation,
        template=account, containers=["app"], grants=grants,
    ) | changes
    patch = shlex.quote(json.dumps(dict(status=dict(approval=approval))))
    api(f"patch podmeshbinding default.{account} --subresource=status --type=merge -p {patch}")


setup_mesh()
# On its first start it waits half a minute for an authority to share.
alpha.succeed("systemctl start --no-block tlsd.service")
alpha.succeed(
    f"install -d -m711 {pki}; cd {pki}; openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out sa.key "
    "&& openssl pkey -in sa.key -pubout -out sa.pub && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
    "-subj /CN=ca -addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.crt"
)
issue("api", "/CN=api", "DNS:aaaaaaaaaaaa.mesh,IP:127.0.0.1")
issue("admin", "/CN=admin/O=system:masters")
issue("caller", "/CN=caller")
issue("worker", f"/CN=system:node:{node}/O=system:nodes")
alpha.succeed(
    f"cd {pki} && openssl req -x509 -key worker.key -subj /CN=system:node:{node}/O=system:nodes "
    "-CA ca.crt -CAkey ca.key -addext extendedKeyUsage=clientAuth "
    "-not_before 20000101000000Z -not_after 20000102000000Z -out worker.expired"
)
issue("serving", f"/CN={node}", f"DNS:{node}")
issue("agent", "/CN=agent")
archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt worker.* serving.* agent.* | base64 -w0")
# As IDR file secrets: group-readable, the groups set by tmpfiles. Kubelet
# reads them as the worker's root.
beta.succeed(
    f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki} && cd {pki} "
    f"&& chmod 0440 worker.* serving.* && systemd-tmpfiles --create --prefix={pki}"
)
alpha.succeed("systemctl start api")
alpha.wait_until_succeeds(f"{ctl} get --raw=/readyz", timeout=long)
api("create -f /etc/crds/")
for kind, plural, scope in [("PodMeshBinding", "podmeshbindings", "Cluster")]:
    create(dict(
        apiVersion="apiextensions.k8s.io/v1", kind="CustomResourceDefinition", metadata=dict(name=f"{plural}.idr.io"),
        spec=dict(group="idr.io", scope=scope, names=dict(kind=kind, plural=plural, singular=kind.lower()), versions=[dict(
            name="v1", served=True, storage=True, subresources=dict(status={}),
            schema=dict(openAPIV3Schema={"type": "object", "x-kubernetes-preserve-unknown-fields": True}),
        )]),
    ))
create(dict(
    apiVersion="storage.k8s.io/v1", kind="CSIDriver", metadata=dict(name="mesh.idr.io"),
    spec=dict(attachRequired=False, podInfoOnMount=True, fsGroupPolicy="None", volumeLifecycleModes=["Ephemeral"]),
))
api("create clusterrolebinding callers --clusterrole=system:kubelet-api-admin --user=caller")
everything = dict(apiGroups=["", "networking.k8s.io", "discovery.k8s.io", "apiextensions.k8s.io", "cilium.io"], resources=["*"], verbs=["*"])
create(dict(apiVersion="rbac.authorization.k8s.io/v1", kind="ClusterRole", metadata=dict(name="cilium"), rules=[everything]))
api("create clusterrolebinding agents --clusterrole=cilium --user=agent")
create(dict(apiVersion="rbac.authorization.k8s.io/v1", kind="ClusterRole", metadata=dict(name="pod-mesh"), rules=[
    dict(apiGroups=["idr.io"], resources=["podmeshbindings"], verbs=["get", "list", "watch"]),
    dict(apiGroups=[""], resources=["namespaces"], resourceNames=["default"], verbs=["get"]),
]))
api("create clusterrolebinding pod-mesh --clusterrole=pod-mesh --group=system:nodes")

beta.succeed("systemctl restart --no-block worker.service worker-containerd.service worker-kubelet.service worker-cilium.service worker-pod-mesh.service")
alpha.wait_until_succeeds(f"{ctl} get node {node}", timeout=long)
patch = shlex.quote(json.dumps(dict(spec=dict(podCIDR="10.61.2.0/24", podCIDRs=["10.61.2.0/24"]))))
api(f"patch node {node} --type=merge -p {patch}")
api("wait --for=condition=Ready nodes --all --timeout=120s")

with subtest("Preissued credentials reach the manager, and waiting for the worker restarts nothing"):
    assert json.loads(beta.succeed("cat /run/idr-kubernetes-runtime/worker.json"))["kubelet"]["clientCertificate"] is None
    beta.wait_until_succeeds("systemctl is-active worker-pod-mesh-credentials", timeout=long)
    current = f"cd {pki} && (cat worker.crt; echo; cat worker.key) | cmp -s - /run/idr-pod-mesh/worker/manager/node.pem"
    beta.succeed(current)
    assert beta.succeed("systemctl show worker-pod-mesh-host -p NRestarts --value").strip() == "0"

with subtest("The manager starts before kubelet has replaced an expired API certificate"):
    beta.succeed(f"cd {pki} && mv worker.crt worker.fresh && mv worker.expired worker.crt",
                 "systemctl restart worker-pod-mesh")
    invocation = "systemctl show -P InvocationID worker-pod-mesh"
    original = beta.succeed(invocation)
    beta.wait_until_succeeds("journalctl -u worker-pod-mesh --invocation=0 -o cat | grep 'Cannot list .*HTTP 401'", timeout=short)
    beta.succeed(f"mv {pki}/worker.fresh {pki}/worker.crt")
    beta.wait_until_succeeds(current, timeout=short)
    assert beta.succeed(invocation) == original

with subtest("Ordinary Pods need neither a binding nor the manager"):
    create(dict(
        apiVersion="v1", kind="Pod", metadata=dict(name="dns", labels=dict(app="dns")),
        spec=dict(nodeName=node, automountServiceAccountToken=False, dnsPolicy="Default", terminationGracePeriodSeconds=0,
                  containers=[dict(name="app", image="local.test/dns:v1", imagePullPolicy="Never")]),
    ))
    api("wait --for=condition=Ready pod/dns --timeout=120s")
    create(dict(apiVersion="v1", kind="Service", metadata=dict(name="dns"), spec=dict(
        clusterIP="10.96.0.10",
        ports=[dict(name="udp", port=53, targetPort=5353, protocol="UDP"), dict(name="tcp", port=53, targetPort=5353, protocol="TCP")],
    )))
    create(dict(
        apiVersion="discovery.k8s.io/v1", kind="EndpointSlice", metadata=dict(name="dns", labels={"kubernetes.io/service-name": "dns"}),
        addressType="IPv4", ports=[dict(name="udp", port=5353, protocol="UDP"), dict(name="tcp", port=5353, protocol="TCP")],
        endpoints=[dict(addresses=[get("pod dns")["status"]["podIP"]], nodeName=node, conditions=dict(ready=True))],
    ))
    assert attachments() == []

beta.wait_until_succeeds(f"{program} {settings} voice {generations['voice']}", timeout=short)
assert beta.execute(f"{program} {settings} other {generations['other']}")[0] == 1

with subtest("A marker alone admits nothing"):
    create(media("media", "forged"))
    beta.wait_until_succeeds("journalctl -u worker-pod-mesh -o cat | grep 'No binding for the Pod'", timeout=short)
    assert attachments() == [] and condition("media", "ContainersReady")["status"] != "True"
    create(dict(apiVersion="idr.io/v1", kind="PodMeshBinding", metadata=dict(name="default.voice"), spec=dict(
        namespace="default", namespaceUID=get("namespace default")["metadata"]["uid"], serviceAccountName="voice",
        template="voice", containers=["app"], credentials=grants,
    )))
    approve(generations["voice"])
    beta.wait_until_succeeds("journalctl -u worker-pod-mesh -o cat | grep 'admitted for another binding'", timeout=short)
    assert attachments() == []
    api("delete pod media --grace-period=0 --force")

uid = get("podmeshbinding default.voice")["metadata"]["uid"]
create(dict(apiVersion="v1", kind="Secret", metadata=dict(name="sip"), stringData=dict(password="one")))

with subtest("A container that can send raw packets keeps the Pod out"):
    risky = media("raw", uid)
    # The runtime does not know this name, and so drops nothing.
    risky["spec"]["containers"][1]["securityContext"] = dict(capabilities=dict(drop=["CAP_NET_RAW"]))
    create(risky)
    beta.wait_until_succeeds("journalctl -u worker-pod-mesh -o cat | grep 'may send raw packets'", timeout=short)
    assert attachments() == []
    api("delete pod raw --grace-period=0 --force")

with subtest("A bound Pod joins the mesh before its application starts"):
    approve(generations["other"])
    create(media("media", uid))
    beta.wait_until_succeeds("journalctl -u worker-pod-mesh -o cat | grep 'another generation of the template'", timeout=short)
    assert attachments() == []
    approve(generations["voice"])
    api("wait --for=condition=Ready pod/media --timeout=90s")
    address = alpha.succeed(sh("media", "cat /run/idr-mesh/address")).strip()
    report = state()
    assert report["address"] == address and address.startswith(mesh_prefix), report
    turn = report["credentials"]["turn"]
    assert turn["result"] == "Current" and turn["started"] == turn["available"] == turn["projected"], turn
    assert condition("media", "idr.io/pod-mesh")["reason"] == "Ready"
    assert get("pod media")["status"]["podIP"].startswith("10.61.2.")
    assert alpha.wait_until_succeeds(request(voice), timeout=short).strip() == "application"

with subtest("Each container sees only what it was granted"):
    assert alpha.succeed(sh("media", "cat /run/turn/turn")).strip() == "first"
    alpha.succeed(sh("media", "! touch /run/turn/x && ! ls /run/idr-mesh-netd.sock /run/idr-pod-mesh"))
    alpha.succeed(sh("media", "! ls /run/turn && ! ls /run/idr-mesh", "helper"))
    beta.succeed("! findmnt -rn -t tmpfs -o TARGET | grep idr-mesh")
    for unit in ["worker-pod-mesh", "worker-pod-mesh-host"]:
        assert "first" not in beta.succeed(f"journalctl -u {unit} -o cat").split()

with subtest("Mesh names follow the installed peers, others the cluster"):
    fetch = box + " wget -T 5 -qO- http://{}:8080/"
    for name in ["gateway.example.test", "222222222222.mesh", "any.wild.example.test"]:
        assert alpha.wait_until_succeeds(sh("media", fetch.format(name)), timeout=short).strip() == "alpha"
    lookup = box + " nslookup -type={} {} 127.0.0.53"
    for name in ["absent.example.test", "absent.wild.example.test"]:
        assert "SERVFAIL" in alpha.succeed(sh("media", lookup.format("aaaa", name) + " 2>&1 || true"))
    assert "NXDOMAIN" in alpha.succeed(sh("media", lookup.format("aaaa", "unknown.mesh") + " 2>&1 || true"))
    assert "192.0.2.7" in alpha.succeed(sh("media", lookup.format("a", "orders.example.test")))
    assert str(ipaddress.ip_address(address)) in alpha.succeed(sh("media", lookup.format("aaaa", f"media.{voice}.mesh"))).split()


def signals():
    return alpha.succeed(sh("media", "cat /tmp/signals")).split().count("hup")


def switch(name):
    return f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test 2>&1"


with subtest("An independent reload waits for the application without a controller turn"):
    before = container()
    extra = inside(f"curl --noproxy '*' --fail --silent --connect-timeout 2 --max-time 4 http://{voice}.mesh:8081/")
    alpha.fail(extra)
    beta.succeed(switch("second"), timeout=long)
    # The same deployment opens a port in the running Pod.
    alpha.wait_until_succeeds(extra, timeout=short)
    assert alpha.succeed(sh("media", "cat /run/turn/turn /tmp/active")).split() == ["second", "second"]
    assert signals() == 1 and container() == before
    beta.wait_until_succeeds("systemctl is-active worker-pod-mesh-credentials", timeout=short)
    assert state()["credentials"]["turn"]["result"] == "Verified"
    assert alpha.succeed(sh("media", "cat /run/idr-mesh/address")).strip() == address

with subtest("A native Secret reloads only in its turn"):
    api("patch secret sip --type=merge -p '{\"stringData\":{\"password\":\"two\"}}'")
    # Kubelet looks at the volume when the Pod changes.
    api("annotate pod media touched=yes")
    alpha.wait_until_succeeds(sh("media", "grep two /run/sip/password"), timeout=long)
    until(lambda: state()["credentials"]["sip"]["result"] == "Waiting")
    available = state()["credentials"]["sip"]["available"]
    assert signals() == 1 and alpha.succeed(sh("media", "cat /tmp/sip")).strip() == "one"
    turn = dict(generation=available, phase="Rolling", attempt="a1", turn=dict(podUID=get("pod media")["metadata"]["uid"]))
    rotations = shlex.quote(json.dumps(dict(status=dict(rotations=dict(sip=turn)))))
    api(f"patch podmeshbinding default.voice --subresource=status --type=merge -p {rotations}")
    alpha.wait_until_succeeds(sh("media", "grep two /tmp/sip"), timeout=short)
    until(lambda: state()["credentials"]["sip"]["result"] == "Verified")
    report = state()["credentials"]["sip"]
    assert report["attempt"] == "a1" and report["projected"] == available, report
    assert signals() == 2

with subtest("A refused credential fails the deployment after one signal"):
    output = beta.fail(switch("refused"), timeout=long)
    assert "worker-pod-mesh-credentials" in output, output
    beta.succeed("journalctl -u worker-pod-mesh-credentials -o cat | grep 'did not accept a credential: default/media (turn)'")
    assert signals() == 3 and state()["credentials"]["turn"]["result"] == "Failed"
    assert condition("media", "idr.io/pod-mesh")["reason"] == "Credential"
    alpha.wait_until_fails(inside(f"getent ahostsv6 {voice}.mesh"), timeout=short)
    beta.succeed("systemctl restart worker-pod-mesh")
    time.sleep(8)
    assert signals() == 3 and state()["credentials"]["turn"]["result"] == "Failed"
    # The application recovers, without a new deployment or another signal.
    alpha.succeed(sh("media", "cp /run/turn/turn /tmp/active"))
    until(lambda: state()["credentials"]["turn"]["result"] == "Verified", seconds=90)
    assert alpha.wait_until_succeeds(request(voice), timeout=short).strip() == "application"
    assert signals() == 3 and container() == before
    beta.succeed(switch("second"), timeout=long)
    assert signals() == 4 and state()["credentials"]["turn"]["result"] == "Verified"
    assert alpha.wait_until_succeeds(request(voice), timeout=short).strip() == "application"

with subtest("The name server's sockets survive a restart of the manager"):
    alpha.succeed(sh("media", f"for i in $(seq 40); do {box} timeout 4 {box} nslookup orders.example.test 127.0.0.53 >/dev/null || exit 1; sleep 0.1; done") + " > /tmp/lookups 2>&1 & echo $! > /tmp/lookups.pid")
    beta.succeed("systemctl restart worker-pod-mesh")
    alpha.wait_until_fails("kill -0 $(cat /tmp/lookups.pid)", timeout=short)
    assert alpha.succeed("cat /tmp/lookups").strip() == ""
    assert alpha.succeed(sh("media", "cat /run/idr-mesh/address")).strip() == address
    assert signals() == 4

with subtest("The Pod stays in service while the mesh agent restarts"):
    since = condition("media", "idr.io/pod-mesh")["lastTransitionTime"]
    markers = "ls /run/idr-mesh-agent/registered | grep -q ^idr-attached-"
    beta.succeed("systemctl stop idr-mesh-agent", f"! {markers}")
    assert alpha.succeed(request(voice)).strip() == "application"
    beta.succeed("systemctl start idr-mesh-agent")
    beta.wait_until_succeeds(markers, timeout=short)
    found = condition("media", "idr.io/pod-mesh")
    assert found["status"] == "True" and found["lastTransitionTime"] == since, found

with subtest("The Pod leaves service once its registration may have expired"):
    beta.succeed("systemctl stop idr-mesh-agent")
    for status in ["False", "True"]:
        alpha.wait_until_succeeds(f"{ctl} get pod media -o json | jq -e '.status.conditions[] | select(.type == \"idr.io/pod-mesh\") | .status == \"{status}\"'", timeout=short)
        if status == "False":
            beta.succeed("systemctl start idr-mesh-agent")

with subtest("A running Pod takes up a new PSK and a new authority of its peer"):
    known = set(attachments())
    wait_registered(alpha, "tlsd")
    create(dict(apiVersion="idr.io/v1", kind="PodMeshBinding", metadata=dict(name="default.shop"), spec=dict(
        namespace="default", namespaceUID=get("namespace default")["metadata"]["uid"], serviceAccountName="shop",
        template="shop", containers=[], trustContainers=["app"], credentials={},
    )))
    approve(generations["shop"], account="shop", containers=[], trustContainers=["app"], grants={})
    shop = media("shop", uid)
    shop["metadata"]["annotations"] = {"idr.io/pod-mesh": f"default.shop/{get('podmeshbinding default.shop')['metadata']['uid']}/r1"}
    trust = dict(driver="mesh.idr.io", readOnly=True, volumeAttributes=dict(view="trust"))
    app = shop["spec"]["containers"][0] | dict(volumeMounts=[
        dict(name="tmp", mountPath="/tmp"), dict(name="idr-mesh-trust", mountPath="/run/idr-mesh", readOnly=True),
    ])
    shop["spec"] |= dict(
        serviceAccountName="shop", containers=[app],
        volumes=[dict(name="tmp", emptyDir={}), dict(name="idr-mesh-trust", csi=trust)],
    )
    create(shop)
    api("wait --for=condition=Ready pod/shop --timeout=90s")

    def over_tls(bundle):
        return (
            "/bin/curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 "
            f"--cacert {bundle} https://tls.example.test:8443/"
        )

    alpha.wait_until_succeeds(sh("shop", over_tls("/tmp/ca.crt")), timeout=short)
    alpha.succeed(sh("shop", "cat /tmp/ca.crt > /tmp/first.crt"))
    before = container("shop")

    # Early in a WireGuard session the ends switch at once, later only at the
    # next handshake.
    psk = "AgIC" * 10 + "AgI="
    for machine, unit in [(alpha, "idr-mesh-apply@tlsd"), (beta, "idr-mesh-attachments")]:
        machine.succeed(f"printf %s '{psk}' > /run/mesh-test-secrets/shop-psk", f"systemctl restart {unit}.service")
    attached = (set(attachments()) - known).pop().removesuffix(".json")
    for machine, enter in [
        (alpha, "ip netns exec idr-mesh-tlsd"),
        (beta, f"nsenter --net=/run/idr-mesh-netns/idr-attached-{attached}-worker.shop/namespace"),
    ]:
        machine.wait_until_succeeds(f"test \"$({enter} wg show idr-mesh preshared-keys | cut -f2)\" = '{psk}'", timeout=long)
    alpha.wait_until_succeeds(sh("shop", over_tls("/tmp/ca.crt")), timeout=short)
    assert container("shop") == before

    authority = f"/var/lib/idr-mesh/shared/tlsd/{mesh_prefix.replace(':', '-')}-555555555555/values/555555555555/ca.json"

    def authorities():
        return json.loads(alpha.succeed(f"cat {authority}"))["value"]["certificates"]

    alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.tlsd | .holdouts.ca == [] and .unlisted.ca == []'", timeout=60)
    first = authorities()[0]
    alpha.succeed(sh("shop", "touch /tmp/hold"))
    alpha.succeed("printf %s another-public-test-tls-ca > /run/mesh-test-secrets/tls-ca", "systemctl start idr-mesh-tls@tlsd.service")
    alpha.wait_until_succeeds(f"jq -e '.value.certificates | length == 2' {authority}", timeout=60)
    alpha.wait_until_succeeds(sh("shop", "grep -q hup /tmp/signals"), timeout=60)
    # The application has yet to load the new authority, so the server keeps
    # the earlier one, with which the application still reaches it.
    time.sleep(5)
    alpha.wait_until_succeeds(sh("shop", over_tls("/tmp/first.crt")), timeout=60)
    assert first in authorities() and len(authorities()) == 2
    alpha.succeed(sh("shop", "rm /tmp/hold"))
    alpha.wait_until_succeeds(f"jq -e '.value.certificates | length == 1' {authority}", timeout=long)
    assert authorities() != [first]
    alpha.wait_until_succeeds(sh("shop", over_tls("/tmp/first.crt") + "; test $? -eq 60"), timeout=60)
    alpha.wait_until_succeeds(sh("shop", over_tls("/tmp/ca.crt")), timeout=60)
    assert container("shop") == before
    api("delete pod shop --timeout=60s")
    beta.wait_until_succeeds("test $(ls /run/idr-pod-mesh/worker/host/records | wc -l) = 1", timeout=short)
    assert set(attachments()) == known

with subtest("CNI releases the mesh without manager, API server or etcd"):
    assert len(attachments()) == 1
    sandbox = beta.succeed("ls /run/idr-pod-mesh/worker/host/records").strip().removesuffix(".json")
    # Kubelet would start containers again in the sandbox that is stopping.
    beta.succeed("systemctl stop worker-kubelet worker-pod-mesh.service worker-pod-mesh-add.socket")
    # While kubelet is stopped, give the helper a volume of a different
    # driver with a name that the mesh driver also uses.
    pods = json.loads(beta.succeed("cat /run/idr-kubernetes-runtime/worker.json"))["kubelet"]["hostRoot"] + "/pods"
    foreign = f"{pods}/trial/volumes/kubernetes.io~csi/idr-mesh"
    data = dict(driverName="other.example", volumeLifecycleMode="Ephemeral")
    beta.succeed(f"mkdir -p {foreign}/mount && touch {foreign}/mount/keep && echo {shlex.quote(json.dumps(data))} > {foreign}/vol_data.json")
    volume = dict(pod="trial", volume="idr-mesh")
    for tag, contents in [("Project", [volume, {}, None]), ("Clear", volume)]:
        packet = json.dumps(dict(tag=tag, contents=contents))
        reply = beta.succeed(shlex.join(["python3", "/etc/request.py", "/run/idr-pod-mesh/worker/host.sock", packet]))
        assert "Not an inline volume" in json.loads(reply)["error"], reply
        beta.succeed(f"test -f {foreign}/mount/keep")
    beta.succeed(f"find {pods}/trial -depth -delete")
    alpha.succeed("systemctl stop api idr-etcd-main@alpha")
    crictl = "crictl --timeout 60s --runtime-endpoint unix:///run/worker-containerd/containerd.sock "
    beta.succeed(crictl + f"stopp {sandbox}")
    assert attachments() == []
    beta.succeed("test -z \"$(ls /run/idr-pod-mesh/worker/host/records)\"")
    alpha.succeed("systemctl start idr-etcd-main@alpha api")
    alpha.wait_until_succeeds(f"{ctl} get --raw=/readyz", timeout=long)
    beta.succeed("systemctl start worker-kubelet worker-pod-mesh-add.socket worker-pod-mesh.service")
    # Kubelet replaces the sandbox, which gets a new identity and name.
    alpha.wait_until_succeeds(sh("media", f"test $(cat /run/idr-mesh/address) != {address}"), timeout=long)
    assert len(attachments()) == 1
    api("wait --for=condition=Ready pod/media --timeout=90s")
    # Its peers learn the new address a moment later.
    assert alpha.wait_until_succeeds(request(voice), timeout=short).strip() == "application"

with subtest("A withdrawn binding fences the running Pod"):
    api("patch podmeshbinding default.voice --type=merge -p '{\"spec\":{\"credentials\":{\"turn\":null}}}'")
    alpha.wait_until_succeeds(sh("media", "! cat /run/turn/turn"), timeout=short)
    assert alpha.succeed(request(voice)).strip() == "application"
    api("patch podmeshbinding default.voice --subresource=status --type=merge -p '{\"status\":{\"approval\":null}}'")
    beta.wait_until_succeeds("test -z \"$(ls /run/idr-mesh-attachments/views)\"", timeout=short)
    alpha.fail(request(voice))
    alpha.wait_until_succeeds(f"{ctl} get pod media -o json | grep Revoked", timeout=short)
    # Such a Pod can run on for long, through later deployments of the worker.
    beta.succeed("systemctl restart worker-pod-mesh")
    # Once it has the lists of Pods and bindings, the manager judges every Pod anew.
    beta.wait_until_succeeds(f"{program} {settings} voice {generations['voice']}", timeout=short)
    alpha.wait_until_succeeds(sh("media", lookup.format("a", "orders.example.test")) + " | grep 192.0.2.7", timeout=short)
    alpha.fail(request(voice))
    api("delete pod media --timeout=60s")
    beta.wait_until_succeeds(f"test -d {pods} && test -z \"$(find {pods} -name 'idr-mesh*' -print -quit)\"", timeout=short)
