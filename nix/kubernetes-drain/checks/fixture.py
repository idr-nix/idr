import base64
import hashlib
import ipaddress
import json
import shlex

ctl = "kubectl --kubeconfig=/etc/admin "
pki = "/run/fixture"
workers = [(east, "pool", "east.222222222222.mesh"), (west, "sibling", "other.222222222222.mesh"), (west, "pool", "west.222222222222.mesh")]
registry = "idr-enrollment"
header = {"version": 2, "cluster": "blue"}


def issue(host, file, subject, server=False):
    ext = "extendedKeyUsage=serverAuth -addext subjectAltName=DNS:drain.test" if server else "extendedKeyUsage=clientAuth"
    host.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {file}.key -out {file}.crt -CA ca.crt -CAkey ca.key -addext {ext}"
    )


def put(host, file, obj):
    host.succeed(f"echo {shlex.quote(json.dumps(obj))} > {file}")


def apply(obj):
    put(east, "/run/obj", obj)
    east.succeed(ctl + "apply -f /run/obj")


def registry_record(suffix, field, value, immutable=False):
    return {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"namespace": registry, "name": "workers" + suffix},
            "immutable": immutable, "data": {field + ".json": json.dumps(value)}}


cri = "crictl --config=/dev/null --runtime-endpoint=unix:///run/pool-runtime/containerd.sock "
# Kubelet collects the sandboxes of deleted Pods only once a minute.
collect = f"{cri}pods --state NotReady -q | xargs -r {cri}rmp; "


def switch(name, action="test"):
    return f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration {action}"


def turn():
    return east.succeed(ctl + "get cm -n kube-system idr-worker-drain -o jsonpath='{.data.operation}'").strip()


def incarnation(host):
    return host.succeed("systemctl show pool-kubelet -p InvocationID --value").strip()


start_all()
with subtest("Register independent workers and grant only the controller permission to evict"):
    for machine in (east, west):
        machine.wait_for_unit("multi-user.target")
        machine.succeed(f"mkdir {pki}")
    east.succeed(f"cd {pki} && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=ca -keyout ca.key -out ca.crt && openssl genrsa -out sa.key 2048")
    west.succeed(f"cd {pki} && echo " + east.succeed(f"cd {pki} && tar cf - ca.key ca.crt | base64 -w0").strip() + " | base64 -d | tar xf -")
    issue(east, "api", "/CN=drain.test", True)
    issue(east, "admin", "/CN=admin/O=system:masters")
    issue(east, "controller", "/CN=blue:drain")
    east.succeed(f"chgrp fixture {pki}/*.key && chmod g+r {pki}/*.key", "systemctl start api controller")
    for machine in (east, west):
        machine.wait_for_unit("pool-runtime.service")
        machine.succeed("gzip -dc /etc/image.tar.gz | ctr -a /run/pool-runtime/containerd.sock -n k8s.io images import --local -")
        issue(machine, "serving", "/CN=fixture", True)
    for machine, unit, node in workers:
        issue(machine, unit, f"/CN=system:node:{node}/O=system:nodes")
    east.wait_until_succeeds(ctl + "get --raw=/readyz", timeout=120)
    east.succeed(ctl + "create namespace " + registry, ctl + "create -f /etc/bootstrap.json", ctl + "create serviceaccount default")
    uids = {}
    records = [registry_record("", "registry", header, True)]
    for machine, unit, node in workers:
        machine.succeed(f"systemctl start --no-block {unit}-kubelet")
    for machine, unit, node in workers:
        east.wait_until_succeeds(ctl + f"get node {node}", timeout=45)
        east.succeed(ctl + f"wait --for=condition=Ready node/{node} --timeout=45s")
        uid = east.succeed(ctl + f"get node {node} -o jsonpath='{{.metadata.uid}}'").strip()
        uids[node] = uid
        machine.succeed("openssl genpkey -algorithm Ed25519 -out /run/proof", f"mkdir -m700 /run/{unit}-keys")
        machine.succeed(f"seed=$(openssl pkey -in /run/proof -outform DER | tail -c 32 | base64 -w0); "
                        f"""jq -n --arg s "$seed" '{{version:1,cluster:"blue",nodeName:"{node}",seed:$s}}' > /run/{unit}-keys/owner.json""")
        key = machine.succeed("openssl pkey -in /run/proof -pubout -outform DER | tail -c 32 | base64 -w0").strip()
        binding = {"version": 1, "nodeName": node, "nodeUID": uid, "cluster": "blue", "publicKey": key}
        put(machine, f"{pki}/{node}", binding)
        inventory = json.loads(machine.succeed("cat /etc/idr-kubernetes-drain.json"))
        identity_file = next(w["identityFile"] for w in inventory["workers"] if w["name"] == unit)
        ips = json.loads(machine.succeed("cat " + identity_file))["nodeIPs"]
        claim = dict(header, nodeName=node, publicKey=key)
        key_hash = base64.b32encode(hashlib.sha256(base64.b64decode(key)).digest()).decode().rstrip("=").lower()
        records.append(registry_record(".key." + key_hash, "claim", claim, True))
        for address in ips:
            records.append(registry_record(".ip." + ipaddress.ip_address(address).packed.hex(), "claim", claim))
        worker_record = dict(claim, nodeUID=uid, bootstrapUID=node, state="active", nodeIPs=ips)
        records.append(registry_record(".node." + node, "worker", worker_record))
    put(east, "/run/registry", {"apiVersion": "v1", "kind": "List", "items": records})
    east.succeed(ctl + "create -f /run/registry")
    # Node Ready can precede the first heartbeat and the CSI registration.
    for registered, expected_uid in uids.items():
        expected = f""" | jq -e 'any(.metadata.ownerReferences[]; .uid == "{expected_uid}")'"""
        east.wait_until_succeeds(ctl + f"get lease -n kube-node-lease {registered} -o json" + expected, timeout=45)
        east.wait_until_succeeds(ctl + f"get csinode {registered} -o json" + expected, timeout=45)

east_node = workers[0][2]
labels = {"app": "fixture"}
selector = {"matchLabels": labels}
spec = {
    "automountServiceAccountToken": False,
    "hostNetwork": True,
    "terminationGracePeriodSeconds": 1,
    "containers": [{"name": "work", "image": "local.test/probe:v1", "imagePullPolicy": "Never"}],
    "volumes": [{"name": "work", "emptyDir": {}}],
}
template = {"metadata": {"labels": labels}, "spec": spec}
replica = {"apiVersion": "apps/v1", "kind": "ReplicaSet", "metadata": {"name": "fixture"},
           "spec": {"replicas": 1, "selector": selector, "template": template}}
