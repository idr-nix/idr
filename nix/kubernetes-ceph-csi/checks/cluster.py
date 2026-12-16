import json
from datetime import timedelta
import shlex

pki = "/var/lib/fixture"
ctl = "kubectl --kubeconfig=/etc/admin "
drivers = ["rbd", "cephfs"]
workers = ["east", "west"]
isolated = "inner"
restricted = "idr.io.node-restriction.kubernetes.io/"
labels = {f"{restricted}csi-{driver}": "true" for driver in drivers}
ip = "10.203.0.1"
fsid = "5b1f0f2c-6c3e-4c0a-9a57-3f0c7d1e2a44"


def run(cmd):
    return machine.succeed(cmd, timeout=timedelta(seconds=100)).strip()


def wait(cmd):
    machine.wait_until_succeeds(cmd, timeout=timedelta(seconds=85))


def api(cmd):
    return run(ctl + cmd)


def node(name):
    return f"{name}.222222222222.mesh"


def certify(name, *extra):
    # Labels the Node from the worker's proof, as the drain controller does.
    proven = json.loads(run("cat /etc/capabilities.json"))[name]
    found = [f"{restricted}{capability}={run(shlex.join(command))}" for capability, command in sorted(proven.items())]
    api(f"label node {node(name)} " + " ".join([*found, *extra]))


def issue(file, subject, address=""):
    usage = "clientAuth" if not address else f"serverAuth -addext subjectAltName=IP:{address}"
    run(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {file}.key -out {file}.crt -CA ca.crt -CAkey ca.key -addext extendedKeyUsage={usage} && chmod g+r {file}.key"
    )


def pod_network():
    # The links between IDR's namespaces carry no forwarded traffic. Give the
    # Pods a path of their own to the API server and Ceph.
    for index, name in enumerate(workers, 1):
        enter = f"nsenter --net=/run/idr-network/namespaces/{name}/namespace"
        run(f"ip link add to-{name} type veth peer name fabric netns /run/idr-network/namespaces/{name}/namespace")
        run(f"ip address add 10.90.{index}.1/30 dev to-{name} && ip link set to-{name} up")
        run(f"{enter} ip address add 10.90.{index}.2/30 dev fabric && {enter} ip link set fabric up")
        run(f"{enter} ip rule add iif pods lookup 100 && {enter} ip route add default via 10.90.{index}.1 table 100")
        run(f"ip route add 10.61.{index}.0/24 via 10.90.{index}.2")


def start_api():
    run(
        f"install -d -m2750 -g fixture {pki} && cd {pki} && openssl req -x509 -noenc -newkey ec "
        "-pkeyopt ec_paramgen_curve:P-256 -subj /CN=ca -keyout ca.key -out ca.crt && openssl genrsa -out sa.key 2048"
    )
    issue("api", "/CN=api", ip)
    issue("admin", "/CN=admin/O=system:masters")
    issue("publisher", "/CN=publisher")
    for index, name in enumerate([*workers, isolated], 2):
        issue(name, f"/CN=system:node:{node(name)}/O=system:nodes")
        issue(f"{name}-serving", f"/CN={node(name)}", f"10.204.0.{index}")
    run("systemctl start api")


def start_ceph():
    run("mkdir -p /var/lib/ceph/{mon,mgr,mds}/ceph-a /var/lib/ceph/osd/ceph-0 /var/log/ceph /run/ceph")
    run("ceph-authtool -C /tmp/mon -g -n mon. --cap mon 'allow *'")
    admin = "/etc/ceph/ceph.client.admin.keyring"
    run(f"ceph-authtool -C {admin} -g -n client.admin --cap mon 'allow *' --cap osd 'allow *' --cap mgr 'allow *' --cap mds 'allow *'")
    run(f"ceph-authtool /tmp/mon --import-keyring {admin}")
    run(f"monmaptool --create --addv a '[v2:{ip}:3300,v1:{ip}:6789]' --fsid {fsid} /tmp/map")
    run("ceph-mon --mkfs -i a --monmap /tmp/map --keyring /tmp/mon")
    run("systemd-run --unit=mon ceph-mon -f -i a")
    wait("ceph -s")
    for role in ["mgr", "mds"]:
        run(f"ceph auth get-or-create {role}.a mon 'allow profile {role}' osd 'allow *' mds 'allow *' > /var/lib/ceph/{role}/ceph-a/keyring")
        run(f"systemd-run --unit={role} ceph-{role} -f -i a")
    osd = "/var/lib/ceph/osd/ceph-0"
    uuid = "55ba2294-3e24-478f-bee0-9dca4c231dd9"
    run(f"cd {osd} && echo bluestore > type && ln -s /dev/vdb block && ceph-authtool -C keyring -n osd.0 -g")
    run(f"ceph-authtool -p {osd}/keyring -n osd.0 | jq -R '{{cephx_secret:.}}' | ceph osd new {uuid} -i -")
    run(f"ceph-osd -i 0 --mkfs --osd-uuid {uuid}")
    run("systemd-run --unit=osd ceph-osd -f -i 0")


def configure_ceph():
    wait("ceph osd stat | grep '1 up'")
    wait("ceph -s | grep 'mgr: a(active'")
    for pool in ["rbd", "meta", "data"]:
        run(f"ceph osd pool create {pool} 8")
    run("rbd pool init rbd")
    run("ceph fs new shared meta data")
    wait("ceph fs status | grep active")
    run("ceph mgr module enable volumes")
    wait("ceph fs subvolumegroup create shared csi")
    credentials()


caps = {
    "rbd": "mon 'profile rbd' mgr 'profile rbd pool=rbd' osd 'profile rbd pool=rbd'",
    "cephfs": "mon 'allow r' mgr 'allow rw' osd 'allow rw tag cephfs *=shared' mds 'allow rw fsname=shared'",
}
caps["expand"] = caps["cephfs"]


def credentials():
    for name, path in json.loads(run("cat /etc/clients.json")).items():
        driver = name.rsplit("-", 1)[0]
        run(f"ceph auth get-or-create-key client.{name} {caps[driver]} > {path}")


def rotate(slot):
    # The storage role's part of a rotation for one client: a new key in Ceph
    # and in the file that the publisher reads.
    for driver in caps:
        create = f"ceph auth get-or-create-key client.{driver}-{slot} {caps[driver]}"
        run(f"{create} > /dev/null && ceph auth rotate client.{driver}-{slot} > /dev/null && {create} > {pki}/{driver}-{slot}")


def generate(slot):
    # A new key in the file that the publisher reads, before Ceph has it, as
    # the module derives it from a generated secret.
    for driver in caps:
        run(f"KEY=$(openssl rand -hex 32) /etc/cephx-key > {pki}/{driver}-{slot}")


def store(slot):
    # The storage role's part after the publisher's: Ceph takes the key from
    # the file, and the client keeps its capabilities.
    for driver in caps:
        entity = f"client.{driver}-{slot}"
        run(f"ceph auth get {entity} -o /tmp/import && sed -i \"s|key = .*|key = $(cat {pki}/{driver}-{slot})|\" /tmp/import && ceph auth import -i /tmp/import")


def provisioners(driver):
    return json.loads(api(f"get pods -n csi-{driver} -l component=provisioner -o json"))["items"]


def install():
    for namespace in [*(f"csi-{driver}-keys" for driver in drivers), "apps"]:
        api(f"create -f /etc/bootstrap/new/{namespace}")
    for path in run("ls /etc/operator/*").splitlines():
        api(f"apply --server-side -f {path}")
    api("apply --server-side -f /etc/bootstrap/admission")
    api("apply --server-side -f /etc/bootstrap/access")
    run("apply-storage")
    for driver in drivers:
        ns = f"csi-{driver}"
        sa = f"system:serviceaccount:{ns}:{ns}-provisioner"
        api(f"auth can-i get secret/client -n {ns}-keys --as={sa}")
        for action in ["list secrets -A", f"get secret/other -n {ns}-keys", "create serviceaccounts --subresource=token -n default"]:
            machine.fail(ctl + f"auth can-i {action} --as={sa}")
        machine.fail(ctl + f"auth can-i patch daemonsets -n {ns} --as=publisher")
    machine.fail(ctl + "auth can-i create storageclasses --as=publisher")


machine.start()
machine.wait_for_unit("east-containerd.service")
box = run("cat /etc/box")
with subtest("Start Ceph while the API server comes up"):
    start_api()
    start_ceph()
with subtest("Two worker namespaces with independent offline runtimes"):
    wait(ctl + "get --raw=/readyz")
    run("systemctl start manager scheduler && systemctl start --no-block east-kubelet west-kubelet")
    pod_network()
with subtest("A CephX cluster with one OSD and one filesystem"):
    configure_ceph()
with subtest("Operator installation and limited credential publication"):
    install()
with subtest("Only approved workers receive storage identities, even with one eligible hostname"):
    for name in workers:
        machine.wait_for_unit(name + "-kubelet.service", timeout=timedelta(seconds=180))
        wait(ctl + f"get node {node(name)}")
    status, message = machine.execute(
        f"kubectl --server=https://{ip}:443 --certificate-authority={pki}/ca.crt "
        f"--client-certificate={pki}/west.crt --client-key={pki}/west.key "
        f"label node {node('west')} {restricted}csi-rbd=true 2>&1"
    )
    assert status != 0 and "not allowed to modify labels" in message, message
    certify("east")
    for driver in drivers:
        # A Node takes both replicas on the Pod network, one on its own.
        running = 2 if driver == "rbd" else 1
        wait(ctl + f"get deployment/csi-{driver}-provisioner -n csi-{driver} -o json | jq -e '.status.readyReplicas == {running}'")
        assert [p["spec"].get("nodeName") for p in provisioners(driver)].count(node("east")) == running
    certify("west")
with subtest("No two provisioners share a leader identity"):
    for driver in drivers:
        ns = f"csi-{driver}"
        api(f"rollout status deployment/{ns}-provisioner -n {ns} --timeout=90s")
        # Two replicas with one identity would both provision. The machine's
        # hostname, which both workers share, must not appear.
        pods = provisioners(driver)
        names = {p["metadata"]["name"] if driver == "rbd" else p["spec"]["nodeName"].replace(".", "-") for p in pods}
        assert len(names) == 2, names
        wait(ctl + f"get leases -n {ns} -o json | jq -e '.items | length == 3'")
        for lease in json.loads(api(f"get leases -n {ns} -o json"))["items"]:
            assert lease["spec"]["holderIdentity"] in names, lease


def create(kind, name, spec):
    resource = dict(apiVersion="v1", kind=kind, metadata=dict(name=name), spec=spec)
    run(f"echo {shlex.quote(json.dumps(resource))} | {ctl}create -f -")


def consume(name):
    create("Pod", name, dict(
        nodeSelector={"kubernetes.io/hostname": node(name), **labels}, hostNetwork=True,
        containers=[dict(
            name="consumer", image="local.test/probe:v1", imagePullPolicy="Never",
            volumeMounts=[dict(name=d, mountPath=f"/{d}") for d in drivers],
        )],
        volumes=[dict(name=d, persistentVolumeClaim=dict(claimName=d)) for d in drivers],
        terminationGracePeriodSeconds=1,
    ))
    api(f"wait pod/{name} --for=condition=Ready --timeout=90s")


def pid(name):
    return run(f"systemctl show {name} -p MainPID --value")


def mounts(name):
    for unit in ["kubelet", "containerd"]:
        table = run(f"cat /proc/{pid(name + '-' + unit)}/mountinfo")
        assert any("/var/lib/kubelet/pods/" in line and " - ceph " in line for line in table.splitlines())
        assert any("/var/lib/kubelet/pods/" in line and "/dev/rbd" in line for line in table.splitlines())


def revision(driver):
    return api(f"get secret/client -n csi-{driver}-keys -o jsonpath='{{.data.userKey}}' | sha256sum")


def user(driver, secret="client"):
    return api(f"get secret/{secret} -n csi-{driver}-keys -o jsonpath='{{.data.userID}}' | base64 -d")


with subtest("Four registrations in distinct kubelet roots"):
    for name in workers:
        wait(ctl + f"get csinode {node(name)} -o json | jq -e '.spec.drivers | length == 2'")
        for driver in drivers:
            plug = f"/var/lib/kubelet/plugins/{driver}.csi.ceph.com/csi.sock"
            kl = f"/proc/{pid(name + '-kubelet')}/root"
            rt = f"/proc/{pid(name + '-containerd')}/root"
            run(f"test -S {kl}{plug} && test {kl}{plug} -ef {rt}{plug}")
            run(f"test -S {kl}/var/lib/kubelet/plugins_registry/{driver}.csi.ceph.com-reg.sock")
            other = "east" if name == "west" else "west"
            run(f"test ! {kl}{plug} -ef /proc/{pid(other + '-kubelet')}/root{plug}")
