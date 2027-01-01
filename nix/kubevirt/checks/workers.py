import json
import shlex
from datetime import timedelta

pki = "/run/fixture"
ctl = "ip netns exec idr-mesh-api kubectl --kubeconfig=/etc/admin "
kv = ctl + "-n kubevirt "
names = ["east", "west"]
addresses = {"east": "0000:00:16.0", "west": "0000:00:17.0"}
pci = "test.idr/edu"
restricted = "idr.io.node-restriction.kubernetes.io/"
groups, initial = {}, {}


def isolated(n):
    return isolation[n] == "userNamespace"


def node(n):
    return f"{n}.bbbbbbbbbbbb.mesh"


def get(command, machine=None, seconds=90):
    return (machine or beta).succeed(command, timeout=timedelta(seconds=seconds)).strip()


def api(command, seconds=90):
    return get(ctl + command, alpha, seconds)


def wait(command, seconds=150, machine=None):
    (machine or alpha).wait_until_succeeds(command, timeout=timedelta(seconds=seconds))


def obj(command):
    return json.loads(api("get " + command + " -o json"))


def create(value, options="create -f -"):
    return get(f"echo {shlex.quote(json.dumps(value))} | {ctl}{options}", alpha)


def stats(paths):
    return get("stat -Lc '%d:%i %t:%T %u:%g %a' " + " ".join(paths)).splitlines()


def host_root(n):
    # Host ID of the worker's root.
    return json.loads(get(f"cat /run/idr-kubernetes-runtime/{n}.json"))["ids"]["root"]["uid"]


def init(n):
    # A process in the mount namespace of the worker's runtime.
    if not isolated(n):
        return get(f"systemctl show -p MainPID --value {n}-containerd")
    return str(json.loads(get(f"cat /run/idr-kubernetes-runtime/{n}.json"))["init"]["pid"])


def issue(name, subject, san="", ca="ca"):
    usage = "serverAuth -addext subjectAltName=" + san if san else "clientAuth"
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={subject} -keyout {name}.key -out {name}.crt -CA {ca}.crt -CAkey {ca}.key "
        f"-addext basicConstraints=critical,CA:FALSE -addext extendedKeyUsage={usage}"
    )


def control_plane():
    alpha.wait_for_unit("idr-etcd-rbac-main.service")
    alpha.succeed(
        f"install -d -m711 {pki} && cd {pki} && openssl genpkey -algorithm EC "
        "-pkeyopt ec_paramgen_curve:P-256 -out sa.key && openssl pkey -in sa.key -pubout -out sa.pub"
    )
    for ca in ["ca", "front-ca"]:
        alpha.succeed(
            f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 -subj /CN={ca} "
            f"-addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -keyout {ca}.key -out {ca}.crt"
        )
    issue("api", "api", "IP:127.0.0.1,IP:10.96.0.1,DNS:aaaaaaaaaaaa.mesh,DNS:dddddddddddd.mesh,DNS:kubernetes.default.svc")
    issue("admin", "admin/O=system:masters")
    issue("bootstrap", "bootstrap/O=system:masters")
    issue("maintenance", "test:drain")
    issue("maintenance-server", "maintenance", "DNS:aaaaaaaaaaaa.mesh")
    issue("caller", "caller")
    issue("manager", "system:kube-controller-manager")
    issue("scheduler", "system:kube-scheduler")
    issue("front", "front", ca="front-ca")
    issue("agent", "agent")
    for n in names:
        issue("worker-" + n, f"system:node:{node(n)}/O=system:nodes")
        issue("serving-" + n, "serving", "DNS:" + node(n))
    alpha.succeed(f"chmod 0440 {pki}/*.key && systemd-tmpfiles --create --prefix={pki}", "systemctl start api")
    wait(ctl + "get --raw=/readyz")
    api("create -f /etc/crds/")
    api("create clusterrolebinding callers --clusterrole=system:kubelet-api-admin --user=caller")
    api("create clusterrolebinding cilium --clusterrole=cluster-admin --user=agent")
    alpha.succeed("systemctl start manager scheduler maintenance")


def devices():
    paths = ["/dev/kvm", "/dev/net/tun", "/dev/vhost-net", "/dev/vfio/vfio"]
    for n in names:
        path = "/sys/bus/pci/devices/" + addresses[n]
        groups[n] = get(f"basename $(readlink {path}/iommu_group)")
        cdev = get(f"ls {path}/vfio-dev")
        paths.extend(["/dev/vfio/" + groups[n], "/dev/vfio/devices/" + cdev])
    assert groups["east"] != groups["west"]
    initial.clear()
    initial.update(zip(paths, stats(paths), strict=True))


def start_workers():
    archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt worker-* serving-* agent.* | base64 -w0")
    get(f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki} && systemd-tmpfiles --create --prefix={pki}")
    beta.wait_for_unit("idr-pci-apply.service")
    devices()
    beta.succeed("systemctl start --no-block east-kubelet west-kubelet east-cilium west-cilium")


def ready_workers():
    # Until the new kubelets report, both Nodes can still be Ready from
    # the previous boot.
    boot = get("cat /proc/sys/kernel/random/boot_id")
    for n in names:
        wait(f"systemctl is-active --quiet {n}-containerd-images", 600, beta)
        wait(ctl + f"wait --for=jsonpath='{{.status.nodeInfo.bootID}}'={boot} node/{node(n)} --timeout=30s", 600)
        wait(ctl + f"wait --for=condition=Ready node/{node(n)} --timeout=30s", 600)


def register(n):
    # Supply the binding that enrollment would issue for this preissued worker.
    directory = f"/var/lib/{n}-keys"
    key = get(
        f"install -d -m700 {directory} && cd {directory} && openssl genpkey -algorithm Ed25519 -out proof && "
        "seed=$(openssl pkey -in proof -outform DER | tail -c 32 | base64 -w0) && "
        f"""jq -n --arg s "$seed" '{{version:1,cluster:"test",nodeName:"{node(n)}",seed:$s}}' > owner.json && """
        "openssl pkey -in proof -pubout -outform DER | tail -c 32 | base64 -w0"
    )
    binding = dict(version=1, cluster="test", nodeName=node(n), nodeUID=obj("node " + node(n))["metadata"]["uid"], publicKey=key)
    write = f"echo {shlex.quote(json.dumps(binding))} > "
    alpha.succeed(write + f"{pki}/{node(n)} && chmod 644 {pki}/{node(n)}")
    get(write + f"{directory}/binding.json")


def install():
    get("systemctl start initialize-apply", alpha, 520)
    for n in names:
        register(n)
    wait(ctl + f"get nodes -l {restricted}kubevirt=enabled,{restricted}user-namespaces=v1 -o json | jq -e '.items | length == 2'")
    wait(ctl + "wait -n kube-system cm/idr-pod-isolation --for=jsonpath='{.data.phase}'=enforced --timeout=30s")
    policy = obj("cm idr-pod-isolation -n kube-system")["data"]
    assert policy["exempt.kubevirt"] == "kubevirt-handler" and "exempt.guests" not in policy, policy
    assert policy["launchers.guests"] == policy["hotplug.guests"] == "system:serviceaccount:kubevirt:kubevirt-controller", policy
    clients()
    assert obj("namespace guests")["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "baseline"


def guest_api():
    # Guests can start while the operator waits for its last readiness
    # probes. Wait for the actual plugin registrations on both workers.
    wait(ctl + r"wait nodes --all --for=jsonpath='{.status.allocatable.test\.idr/edu}'=1 --timeout=60s", 480)
    wait(ctl + "get --raw=/apis/subresources.kubevirt.io/v1")


def clients():
    # The first Pod on a worker waits until Cilium has compiled its programs.
    # Started here, these Pods get that done before the handlers arrive.
    for n in names:
        create(dict(apiVersion="v1", kind="Pod", metadata=dict(name="client-" + n), spec=dict(
            hostUsers=False, nodeSelector={"kubernetes.io/hostname": node(n)}, terminationGracePeriodSeconds=0,
            containers=[dict(name="client", image="local.test/guest:v1", imagePullPolicy="Never")])))


def verify_workers():
    contract = json.loads(get("cat /etc/handler.json"))
    pods = obj("pods -n kubevirt")["items"]
    handlers = [p for p in pods if p["metadata"]["labels"].get("kubevirt.io") == "virt-handler"]
    assert {p["spec"]["nodeName"] for p in handlers} == set(map(node, names))
    for p in pods:
        assert p["spec"].get("hostUsers", True) == (p in handlers), p["metadata"]["name"]
    for p in handlers:
        paths = {v["name"]: v["hostPath"]["path"] for v in p["spec"]["volumes"] if "hostPath" in v}
        assert paths == contract["hostPaths"], paths
        assert p["spec"]["serviceAccountName"] == contract["serviceAccount"]
        assert p["metadata"]["annotations"]["idr.io/daemon-maintenance"] == "true"
    for n in names:
        resources = obj("node " + node(n))["status"]["allocatable"]
        assert resources[pci] == "1", resources
        assert all(resources[r] not in ("", "0") for r in contract["deviceResources"]), resources
        handler = container(n, "virt-handler")
        assert get(f"ls /proc/{handler}/root/sys/bus/pci/devices") == addresses[n]
        root = host_root(n)
        assert (root != 0) == isolated(n)
        assert get(f"awk '/^Uid:/{{print $2}}' /proc/{handler}/status") == str(root)
        if isolated(n):
            inside = get(f"cd /proc/{init(n)}/root/dev && find vfio -not -type d | sort").split()
            assert inside[-1] == "vfio/vfio" and "vfio/" + groups[n] in inside and len(inside) == 3, inside
            get(f"test ! -e /proc/{init(n)}/root/dev/kmsg && test ! -e /proc/{init(n)}/root/dev/vda")
    check_host()


def check_host():
    current = stats(initial)
    assert current == list(initial.values()), (initial, current)


def container(n, name, pod=""):
    cri = f"crictl --config=/dev/null --runtime-endpoint unix:///run/{n}-containerd/containerd.sock "
    label = f"--label io.kubernetes.pod.uid={pod} " if pod else ""
    cid = get(cri + f"ps {label}--name '^{name}$' -q")
    assert len(cid.split()) == 1, (n, name, cid)
    return pid_on_host(n, get(cri + f"inspect {cid} | jq -r .info.pid"))


def pid_on_host(n, pid):
    # containerd reports PIDs of its own namespace.
    if not isolated(n):
        return pid
    return get(
        f"ns=$(readlink /proc/{init(n)}/ns/pid); for s in $(grep -lE '^NSpid:.*[[:space:]]{pid}([[:space:]]|$)' /proc/[0-9]*/status); do "
        f"p=${{s#/proc/}}; p=${{p%/status}}; set -- $(grep ^NSpid: $s); "
        f"[ \"$3\" = {pid} ] && grep -q '/system-{n}.slice/' /proc/$p/cgroup && echo $p; done; true"
    )


def volume(name, n, data):
    # An operator creates local volumes for the worker's IDs.
    owner = host_root(n) + 107
    path = f"/srv/{name}"
    get(
        f"install -d -m755 {path} && cd {path} && printf '{data}\\n' >disk.img && truncate -s 128M disk.img && "
        f"chown {owner}:{owner} disk.img . && chmod 0600 disk.img"
    )
    spec = dict(accessModes=["ReadWriteOnce"], storageClassName="", volumeMode="Filesystem")
    terms = [dict(matchExpressions=[dict(key="kubernetes.io/hostname", operator="In", values=[node(n)])])]
    create(dict(
        apiVersion="v1", kind="PersistentVolume", metadata=dict(name="pv-" + name),
        spec=dict(**spec, local=dict(path=path), capacity={"storage": "128Mi"},
                  persistentVolumeReclaimPolicy="Retain", nodeAffinity=dict(required=dict(nodeSelectorTerms=terms))),
    ))
    create(dict(
        apiVersion="v1", kind="PersistentVolumeClaim", metadata=dict(name="pv-" + name, namespace="guests"),
        spec=dict(**spec, volumeName="pv-" + name, resources=dict(requests={"storage": "128Mi"})),
    ))


def guest(name, volumes, devices={}, namespace="guests", **extra):
    boot = {
        "kernelArgs": "console=ttyS0 quiet rdinit=/init panic=-1",
        "container": {
            "image": "local.test/guest:v1", "imagePullPolicy": "Never",
            "kernelPath": "/boot/bzImage", "initrdPath": "/boot/initrd",
        },
    }
    spec = {
        "terminationGracePeriodSeconds": 0,
        "domain": {
            "devices": {
                "disks": [{"name": v["name"], "disk": {"bus": "virtio"}} for v in volumes],
                "logSerialConsole": True,
                "interfaces": [{"name": "default", "masquerade": {}}],
                **devices,
            },
            "firmware": {"kernelBoot": boot},
            "memory": {"guest": "256Mi"},
        },
        "volumes": volumes,
        "networks": [{"name": "default", "pod": {}}],
        **extra,
    }
    create({
        "apiVersion": "kubevirt.io/v1", "kind": "VirtualMachine", "metadata": {"name": name, "namespace": namespace},
        "spec": {"runStrategy": "Always", "template": {
            "metadata": {"labels": {"app": name}, "annotations": {"idr.io/disposable-empty-dir": "true"}}, "spec": spec}},
    })


def running(name, seconds=180):
    wait(ctl + f"-n guests wait vmi/{name} --for=condition=Ready --timeout=10s", seconds)


def launch():
    guests = list(names)
    for n in names:
        volume(n, n, f"{n}-initial-data-before-guest-boot-0000")
        guest(
            n, [{"name": "data", "persistentVolumeClaim": {"claimName": "pv-" + n}}],
            {"hostDevices": [{"name": "edu", "deviceName": pci}]},
            nodeSelector={"kubernetes.io/hostname": node(n)}, evictionStrategy="None",
        )
    if isolated("east"):
        guests.append("mobile")
        guest("mobile", [{"name": "data", "emptyDisk": {"capacity": "128Mi"}}], evictionStrategy="LiveMigrate")
    for name in guests:
        running(name)


def launcher(name):
    pods = obj(f"pods -n guests -l app={name},kubevirt.io=virt-launcher")["items"]
    return max(pods, key=lambda p: p["metadata"]["creationTimestamp"])["metadata"]


def disk(n):
    return get(f"head -c36 /srv/{n}/disk.img")


def console(uid):
    name = api(f"-n guests get pods -l kubevirt.io/created-by={uid} --sort-by=.metadata.creationTimestamp -o name").split()[-1]
    return ctl + f"-n guests logs {name} -c guest-console-log"


def qemu(n):
    # The systemd cgroup driver of a host worker writes the Pod's UID with
    # underscores.
    pod = launcher(n)["uid"].replace("-", "[-_]")
    found = get(
        f"for p in $(pgrep -f '^/usr/(libexec|bin)/qemu-(kvm|system)'); do "
        f"if grep -q '/system-{n}.slice/.*pod{pod}' /proc/$p/cgroup; then echo $p; fi; done"
    )
    assert found.isdigit(), found
    return found


def verify_guest(n, previous):
    vmi = obj("vmi -n guests " + n)
    assert vmi["status"]["nodeName"] == node(n)
    uid = vmi["metadata"]["uid"]
    log = console(uid)
    wait(log + " | grep GUEST-USERSPACE-READY")
    output = get(log, alpha)
    assert "1234:11e8" in output and previous in output, output[-1500:]
    value = disk(n)
    assert value != previous and value in output
    compute = container(n, "compute", launcher(n)["uid"])
    paths = ["/dev/kvm", "/dev/vfio/vfio", "/dev/vfio/" + groups[n]]
    for path, seen in zip(paths, stats([f"/proc/{compute}/root{p}" for p in paths]), strict=True):
        assert seen.split()[0] != initial[path].split()[0] and seen.split()[1] == initial[path].split()[1], (path, seen)
    peer = "west" if n == "east" else "east"
    get(f"test ! -e /proc/{compute}/root/dev/vfio/{groups[peer]}")
    process = qemu(n)
    fds = get(f"ls -l /proc/{process}/fd | grep -E 'vfio|kvm'")
    assert "kvm-vcpu" in fds and "vfio-device" in fds and "/dev/vfio/" + groups[n] in fds, fds
    assert get(f"awk '/^Uid:/{{print $2}}' /proc/{process}/status") == str(host_root(n) + 107)
    assert get(f"stat -c %u /srv/{n}/disk.img") == str(host_root(n) + 107)
    check_host()
    return uid, value


def set_running(run):
    patch = shlex.quote(json.dumps({"spec": {"runStrategy": "Always" if run else "Halted"}}))
    for n in names:
        api(f"-n guests patch vm {n} --type merge -p {patch}")
    if not run:
        wait(ctl + "-n guests get vmi -o json | jq -e '.items==[]'")
        return
    for n in names:
        running(n)


def restage(uid):
    old = launcher("east")
    mounts = f"/proc/{container('east', 'virt-handler')}/mountinfo"

    def count(pod):
        return f"grep -c ' /pods/{pod['uid']}/[^ ]*pv-east ' {mounts}"

    get(count(old))
    get("echo pv-east > /run/restage && systemctl start --no-block east-restage")
    wait(ctl + f"-n guests wait --for=delete pod/{old['name']} --timeout=30s")
    wait(f'test "$({count(old)})" = 0', machine=beta)
    assert obj("node " + node("east"))["spec"]["unschedulable"]
    get("rm /run/restage")
    wait("systemctl show east-restage -p ActiveState --value | grep -x inactive", machine=beta)
    assert get("systemctl show east-restage -p Result --value") == "success"
    assert not obj("node " + node("east"))["spec"].get("unschedulable", False)
    wait(ctl + f"-n guests get vmi east -o json | jq -e '.metadata.uid!=\"{uid}\"'")
    running("east")
    get(count(launcher("east")))


def refuse():
    # A guest outside the declared namespaces gets an isolated launcher.
    api("create namespace others")
    guest("anonymous", [{"name": "data", "emptyDisk": {"capacity": "16Mi"}}], namespace="others")
    wait(ctl + "-n others get events | grep 'List this namespace in idr.kubevirt-cluster.guests'", 60)
    api("-n others delete vm anonymous")
    # In a guest namespace, only the launchers of KubeVirt's controller share
    # the worker's users, whoever else creates a Pod, an administrator too.
    def impostor(**spec):
        return dict(apiVersion="v1", kind="Pod", metadata=dict(name="impostor", namespace="guests", labels={"kubevirt.io": "virt-launcher"}),
                    spec=dict(containers=[dict(name="client", image="local.test/guest:v1", imagePullPolicy="Never")], **spec))

    created = json.loads(create(impostor(), "create --dry-run=server -o json -f -"))
    assert created["spec"]["hostUsers"] is False, created["spec"]
    status, output = alpha.execute(f"echo {shlex.quote(json.dumps(impostor(hostUsers=True)))} | {ctl}create --dry-run=server -f - 2>&1")
    assert status != 0 and "requires spec.hostUsers to be false" in output, output
    launcher = obj("pods -n guests -l kubevirt.io=virt-launcher")["items"][0]
    recorded = launcher["metadata"]["annotations"]["idr.io/isolation-exception"]
    assert "hostUsers" not in launcher["spec"] and recorded == obj("cm idr-pod-isolation -n kube-system")["metadata"]["uid"], launcher
    image = shlex.quote(json.dumps([dict(op="replace", path="/spec/containers/0/image", value="local.test/other:v1")]))
    status, output = alpha.execute(f"{ctl}-n guests patch pod {launcher['metadata']['name']} --dry-run=server --type json -p {image} 2>&1")
    assert status != 0 and "cannot change" in output, output


def refuse_skip():
    # Bootstrap applies the namespace before the rest of the operator.
    running = obj("kubevirt kubevirt -n kubevirt")["status"]["observedKubeVirtVersion"]
    assert obj("namespace kubevirt")["metadata"]["annotations"]["idr.io/kubevirt-version"] == running
    major, minor = running[1:].split(".")[:2]
    annotate = ctl + "annotate --dry-run=server --overwrite namespace kubevirt idr.io/kubevirt-version="
    skip = f"v{major}.{int(minor) + 2}.0"
    # The refused command fails, and commands run with pipefail.
    wait(f"({annotate}{skip} 2>&1 || true) | grep -F 'KubeVirt {skip} skips a minor release after {running},'", 60)
    alpha.succeed(f"{annotate}v{major}.{int(minor) + 1}.0")


def restart_handler(n):
    pod = [p for p in obj("pods -n kubevirt -l kubevirt.io=virt-handler")["items"] if p["spec"]["nodeName"] == node(n)][0]
    api("-n kubevirt delete pod " + pod["metadata"]["name"], 120)
    # The DaemonSet can still report the old Pod as available.
    wait(kv + f"get pods -l kubevirt.io=virt-handler --field-selector spec.nodeName={node(n)} -o json | "
         "jq -e 'any(.items[]; any(.status.conditions[]?; .type==\"Ready\" and .status==\"True\"))'", 180)
    wait(kv + "rollout status ds/virt-handler --timeout=10s", 180)


def probe_propagation():
    # The handler shares this directory with the launchers of its worker only.
    path = "/var/run/kubevirt/probe"
    inside = f"nsenter -t {container('east', 'virt-handler')} -a /bin/sh -c 'PATH=/usr/bin:/usr/sbin; "
    get(inside + f"mkdir {path} && mount -t tmpfs probe {path}'")
    seen = {p: get(f"grep -c kubevirt/probe /proc/{p}/mountinfo || true") for p in ["1", *map(init, names)]}
    get(inside + f"umount {path} && rmdir {path}'")
    assert seen == {"1": "0", init("east"): "1", init("west"): "0"}, seen


def hotplug(n):
    data = "hotplug-data-from-a-second-volume-00"
    volume("hot", n, data)
    path = "/spec/template/spec/"
    add = [
        dict(op="add", path=path + "domain/devices/disks/-", value=dict(name="hot", disk=dict(bus="virtio"))),
        dict(op="add", path=path + "volumes/-", value=dict(name="hot", persistentVolumeClaim=dict(claimName="pv-hot", hotpluggable=True))),
    ]
    api(f"-n guests patch vm {n} --type json -p " + shlex.quote(json.dumps(add)))
    status = ctl + f"-n guests get vmi {n} -o json | jq -e "
    wait(status + "'any(.status.volumeStatus[]; .name==\"hot\" and .phase==\"Ready\")'", 120)
    uid = obj("vmi -n guests " + n)["metadata"]["uid"]
    wait(console(uid) + f" | grep -a {data}", 60)

    attachment = obj("pods -n guests -l kubevirt.io=hotplug-disk")["items"][0]
    assert "hostUsers" not in attachment["spec"] and attachment["spec"]["serviceAccountName"] == "default"
    # The same Pod from anyone but KubeVirt's controller stays isolated.
    copy = dict(apiVersion="v1", kind="Pod", spec=attachment["spec"], metadata={
        k: attachment["metadata"][k] for k in ["namespace", "generateName", "labels", "ownerReferences"]})
    copied = json.loads(create(copy, "create --dry-run=server -o json -f -"))
    assert copied["spec"]["hostUsers"] is False

    remove = [dict(op="remove", path=path + "domain/devices/disks/1"), dict(op="remove", path=path + "volumes/1")]
    api(f"-n guests patch vm {n} --type json -p " + shlex.quote(json.dumps(remove)))
    wait(status + "'all(.status.volumeStatus[]; .name!=\"hot\")'", 120)
    wait(ctl + "-n guests get pods -l kubevirt.io=hotplug-disk -o json | jq -e '.items==[]'", 120)


def restart_runtime():
    before = [qemu(n) for n in names]
    get("systemctl restart east-containerd", seconds=240)
    wait(ctl + f"wait --for=condition=Ready node/{node('east')} --timeout=10s")
    assert [qemu(n) for n in names] == before


def service(name):
    # Ordinary isolated Pods on both workers reach the guest by a Service.
    api("wait --for=condition=Ready pod/client-east pod/client-west --timeout=80s")
    create(dict(apiVersion="v1", kind="Service", metadata=dict(name=name, namespace="guests"),
                spec=dict(selector=dict(app=name), ports=[dict(name="http", port=80), dict(name="echo", port=7)])))
    return api(f"-n guests get service {name} -o jsonpath='{{.spec.clusterIP}}'")


def reach(address, marker):
    for n in names:
        wait(ctl + f"exec client-{n} -- wget -T 3 -qO- http://{address}/ | grep -x {marker}", 60)


def migrate():
    address = service("mobile")
    before = obj("vmi -n guests mobile")
    source = launcher("mobile")["name"]
    [target] = [node(n) for n in names if node(n) != before["status"]["nodeName"]]
    uid = before["metadata"]["uid"]
    wait(console(uid) + " | grep GUEST-USERSPACE-READY")
    boot = get(console(uid) + " | grep -a -A1 BOOT-ID", alpha).split()[-1]
    reach(address, boot)
    assert any(c["type"] == "LiveMigratable" and c["status"] == "True" for c in before["status"]["conditions"]), before["status"]
    # A drain requests the same migration and reads the same results.
    create({
        "apiVersion": "kubevirt.io/v1", "kind": "VirtualMachineInstanceMigration",
        "metadata": {"name": "relocate", "namespace": "guests"},
        "spec": {"vmiName": "mobile", "addedNodeSelector": {"kubernetes.io/hostname": target}},
    })
    wait(ctl + "-n guests get vmim relocate -o json | jq -e '.status.phase==\"Succeeded\"'", 180)
    after = obj("vmi -n guests mobile")
    state = after["status"]["migrationState"]
    assert after["metadata"]["uid"] == uid and state["completed"] and not state.get("failed"), state
    assert state["sourceNode"] == before["status"]["nodeName"], state
    assert state["targetNode"] == after["status"]["nodeName"] == target, state
    arrived = launcher("mobile")
    assert (state["sourcePod"], state["targetPod"]) == (source, arrived["name"]), state
    job = obj("vmim -n guests relocate")["metadata"]["uid"]
    assert state["migrationUid"] == arrived["labels"]["kubevirt.io/migrationJobUID"] == job, (state, arrived["labels"])
    # New connections from both workers find the same running guest, although
    # its Pod has another address now.
    old = before["status"]["interfaces"][0]["ipAddress"]
    assert old
    wait(ctl + f"-n guests get vmi mobile -o json | jq -e '.status.interfaces[0].ipAddress | . and . != \"\" and . != \"{old}\"'", 60)
    reach(address, boot)
    # Memory and the copied disk: the guest prints its boot ID and then its
    # disk, which holds the same ID.
    wait(console(uid) + f" | tr -d '\\r' | uniq -d | grep -ax {boot}", 60)


start_all()
control_plane()
start_workers()
ready_workers()
with subtest("KubeVirt installs with Pod isolation in force"):
    install()
    guest_api()
    launch()
    wait(kv + "wait kubevirt/kubevirt --for=jsonpath='{.status.phase}'=Deployed --timeout=60s", 480)
    print(api("get pods -n kubevirt -o wide"))
    verify_workers()
with subtest("Guests get their own disk and PCI function"):
    east, west = [verify_guest(n, n + "-initial") for n in names]
with subtest("A volume attaches to a running guest through an authorized Pod"):
    hotplug("east")
with subtest("Guests survive a restart of their runtime"):
    restart_runtime()
    assert verify_guest("west", "west-initial") == west

# Each check continues with a part of the scenario that does not depend on
# the isolation of its east worker.
if isolated("east"):
    with subtest("Only KubeVirt's launchers in guest namespaces share the worker's users"):
        refuse()
    with subtest("An operator that skips a minor release of KubeVirt is refused"):
        refuse_skip()
    with subtest("Mounts of a handler stay in its worker"):
        probe_propagation()
    with subtest("A guest moves between the workers while a Service reaches it"):
        migrate()
else:
    with subtest("The drain controller evicts a pinned guest to stage its volume again"):
        # A handler that starts beside the guest has its volumes among its
        # mounts and must release them with the guest.
        restart_handler("east")
        restage(east[0])
        assert verify_guest("east", east[1])[0] != east[0]
        assert verify_guest("west", "west-initial") == west
    with subtest("Workers and guests return after a reboot"):
        data = [disk(n) for n in names]
        # The clients ignore SIGTERM and would hold up the shutdown.
        api("delete pod client-east client-west")
        set_running(False)
        beta.reboot()
        beta.wait_for_shutdown()
        beta.start()
        start_workers()
        ready_workers()
        wait(kv + "rollout status ds/virt-handler --timeout=10s", 180)
        guest_api()
        set_running(True)
        verify_workers()
        for n, value in zip(names, data):
            verify_guest(n, value)
