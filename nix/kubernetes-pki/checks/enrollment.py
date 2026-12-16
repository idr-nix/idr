import base64
import hashlib
import ipaddress
import json
from datetime import timedelta


run = machine.succeed
wait = machine.wait_until_succeeds
admin = "kubectl --kubeconfig=/etc/admin"
anonymous = "kubectl --kubeconfig=/etc/anonymous"
seed = "kubectl --kubeconfig=/etc/seed"
approver = "kubectl --kubeconfig=/etc/approver"
published = (
    f"{admin} get configmap kube-root-ca.crt -n default -o json "
    "| jq -j '.data[\"ca.crt\"]' | cmp - /var/lib/pki/api-ca.crt"
)
client = "/var/lib/east-pki/kubelet-client-current.pem"
serving = "/var/lib/east-pki/kubelet-server-current.pem"
node = f"{admin} --client-certificate={client} --client-key={client}"
address = "ip addr add 192.0.2.10/32 dev lo"
health = "curl -fsS --cert /var/lib/pki/admin.crt --key /var/lib/pki/admin.key https://east:10250/healthz"
timeout = timedelta(seconds=45)


def issue(name: str, ca: str, subject: str, san: str = "") -> None:
    extensions = "-addext extendedKeyUsage=clientAuth"
    if san:
        extensions = f"-addext extendedKeyUsage=serverAuth -addext subjectAltName={san}"
    run(
        "cd /var/lib/pki && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj {subject} -keyout {name}.key -out {name}.crt -CA {ca}.crt -CAkey {ca}.key {extensions}"
    )


def trust(*authorities: str) -> None:
    files = " ".join(name + ".crt" for name in ("admin-ca", *authorities))
    run(f"cd /var/lib/pki && cat {files} > clients.new && mv clients.new clients.pem")


def reconnect() -> None:
    # Drop existing TLS sessions so the next Lease update needs the current key.
    run("ss -K state established sport = :6443")
    lease = f"{admin} get lease -n kube-node-lease east -o jsonpath='{{.spec.renewTime}}'"
    before = run(lease)
    wait(f"now=$({lease}) && test -n \"$now\" && test \"$now\" != '{before}'", timeout=timeout)


def request(name: str, body: str, caller: str = node, **overrides: object) -> str:
    csr = {
        "apiVersion": "certificates.k8s.io/v1",
        "kind": "CertificateSigningRequest",
        "metadata": {"name": name},
        "spec": {
            "signerName": "kubernetes.io/kubelet-serving",
            "request": body,
            "usages": ["digital signature", "server auth"],
            **overrides,
        },
    }
    return f"echo '{json.dumps(csr)}' | {caller} create -f -"


def pending(name: str) -> None:
    status = json.loads(run(f"{admin} get csr {name} -o json"))["status"]
    assert not status.get("conditions") and not status.get("certificate"), (name, status)


machine.wait_for_unit("store")
machine.wait_for_unit("containerd")
run(address)
run("install -d -m 0711 /var/lib/pki")
for ca in [
    "api-ca", "new-api-ca", "admin-ca", "approver-ca", "next-approver-ca",
    "seed-ca", "node-ca", "serving-ca", "next-ca", "next-serving-ca", "external-ca", "fresh-ca",
]:
    run(
        "cd /var/lib/pki && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={ca} -addext basicConstraints=critical,CA:TRUE -keyout {ca}.key -out {ca}.crt"
    )
issue("admin", "admin-ca", "/CN=operator/O=system:masters")
issue("manager", "admin-ca", "/CN=system:kube-controller-manager")
issue("approver", "approver-ca", "/CN=blue:approver")
issue("enrolled", "admin-ca", "/CN=blue:enrolled")
issue("replacement", "next-approver-ca", "/CN=blue:next")
run("chmod 0440 /var/lib/pki/approver.* /var/lib/pki/enrolled.* && systemd-tmpfiles --create --prefix=/var/lib/pki")
issue("api", "api-ca", "/CN=api", "DNS:api.test")
issue("seed", "seed-ca", "/CN=system:node:east")
for suffix, authority in [("", "external-ca"), ("-new", "fresh-ca")]:
    issue("external" + suffix, authority, "/CN=system:node:east/O=system:nodes")
    issue("east" + suffix, authority, "/CN=east", "DNS:east")
run("cd /var/lib/pki && openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out jwt.key && openssl pkey -in jwt.key -pubout -out jwt.pub")
trust("seed-ca", "node-ca", "approver-ca")

with subtest("an anonymous kubeconfig has a valid user reference but no credentials"):
    config = json.loads(run(f"{anonymous} config view --minify -o json"))
    user = config["contexts"][0]["context"]["user"]
    assert user and config["users"] == [{"name": user, "user": {}}]

with subtest("the bootstrap identity needs an explicit grant and cannot choose another node"):
    run("systemctl start api")
    wait(f"{admin} get --raw /readyz", timeout=timeout)
    machine.fail(f"{seed} get csr")
    run(f"{admin} apply -f /etc/bindings.json")
    run(f"{admin} apply -f /etc/before.json")
    run("systemctl restart old-approver new-approver other-approver")
    machine.fail(f"{approver} get nodes")
    machine.fail(f"{approver} get secrets")
    run("systemctl start signer")
    wait(published, timeout=timeout)
    machine.fail(f"{seed} auth can-i get nodes/east")
    run(
        "openssl req -new -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 -keyout /run/other.key "
        "-subj /CN=system:node:west/O=system:nodes -out /run/other.csr"
    )
    run(request("other", run("base64 -w0 /run/other.csr"), seed,
                signerName="kubernetes.io/kube-apiserver-client-kubelet",
                usages=["digital signature", "client auth"]))
    denied = machine.fail(
        f"{admin} get csr other -o json | jq '.status.conditions=[{{type:\"Approved\",status:\"True\"}}]' | "
        f"{approver} replace --raw /apis/certificates.k8s.io/v1/certificatesigningrequests/other/approval -f - 2>&1"
    )
    assert "Forbidden" in denied and "kubernetes.io/kube-apiserver-client-kubelet" in denied
    run("systemctl start automatic")
    wait(f"openssl verify -CAfile /var/lib/pki/node-ca.crt {client}", timeout=timeout)
    wait(f"{admin} get lease -n kube-node-lease east", timeout=timeout)
    pending("other")

with subtest("only the enrolled node's exact serving profile receives approval"):
    wait(f"openssl verify -CAfile /var/lib/pki/serving-ca.crt {serving}", timeout=timeout)
    wait(f"{health} --cacert /var/lib/pki/serving-ca.crt", timeout=timeout)
    initial = run(
        f"{admin} get csr -o json | jq -jr '.items[] | select(.spec.signerName == \"kubernetes.io/kubelet-serving\") | .spec.request'"
    )
    run(request("seed-serving", initial, seed))
    run(request("wrong-usage", initial, usages=["digital signature", "client auth"]))
    run(request("wrong-signer", initial, signerName="example.org/other"))
    raw = bytearray(base64.b64decode(initial))
    run(request("trailing", base64.b64encode(raw + raw).decode()))
    raw[-50] = ord("B") if raw[-50] == ord("A") else ord("A")
    machine.fail(request("broken", base64.b64encode(raw).decode()))
    # Use the same subject encoding as kubelet so only the SANs differ.
    run("printf '[req]\\nstring_mask=default\\n' >/run/req.cnf")
    for name, sans in [
        ("wrong-ip", "DNS:east,IP:192.0.2.11"),
        ("extra-name", "DNS:east,DNS:west,IP:192.0.2.10"),
        ("extra-uri", "DNS:east,IP:192.0.2.10,URI:spiffe://other/worker"),
    ]:
        body = run(
            "openssl req -new -config /run/req.cnf -key /run/other.key -subj /O=system:nodes/CN=system:node:east "
            f"-addext subjectAltName={sans} | base64 -w0"
        )
        run(request(name, body))
    trust("seed-ca", "node-ca", "approver-ca", "next-approver-ca")
    run(f"{admin} apply -f /etc/overlap.json")
    invocation = "systemctl show old-approver -p InvocationID --value"
    old = run(invocation)
    run("cd /var/lib/pki && cp approver.crt /run/retired.crt && cp approver.key /run/retired.key")
    run("cd /var/lib/pki && cp replacement.crt approver.crt && cp replacement.key approver.key")
    reconnect()
    run(request("control", initial))
    wait(f"{admin} get csr control -o json | jq -e '.status.certificate != null'", timeout=timeout)
    run(f"{admin} apply -f /etc/rotated.json")
    machine.wait_until_fails(
        f"{approver} --client-certificate=/run/retired.crt --client-key=/run/retired.key get csr",
        timeout=timeout,
    )
    assert run(invocation) == old
    for name in ["seed-serving", "wrong-usage", "wrong-signer", "trailing", "wrong-ip", "extra-name", "extra-uri"]:
        pending(name)

with subtest("reboot without bootstrap trust and change addresses and both signers"):
    uid = run(f"{admin} get node east -o jsonpath='{{.metadata.uid}}'")
    trust("node-ca", "next-ca", "next-approver-ca")
    machine.wait_until_fails(f"{seed} get csr", timeout=timeout)
    run("systemctl stop automatic signer && systemctl kill --signal=SIGKILL api")
    pairs = f"sha256sum {client} {serving}"
    before_reboot = run(pairs)
    run(f"cp -L {client} /var/lib/pki/old.pem")
    run("cd /var/lib/pki && cp next-ca.crt node-ca.crt && cp next-ca.key node-ca.key && cp next-serving-ca.crt serving-ca.crt && cp next-serving-ca.key serving-ca.key")
    run("cat /var/lib/pki/new-api-ca.crt >> /var/lib/pki/api-ca.crt")
    machine.reboot()
    machine.wait_for_shutdown()
    machine.start()
    machine.wait_for_unit("store")
    machine.wait_for_unit("containerd")
    machine.wait_for_unit("new-approver")
    assert run(pairs) == before_reboot
    run(address)
    run("ip addr add 192.0.2.12/32 dev lo && systemctl start moved api")
    health += " --resolve east:10250:192.0.2.12"
    wait(f"{admin} get --raw /readyz", timeout=timeout)
    run("systemctl start signer")
    wait(published, timeout=timeout)
    wait("journalctl -u new-approver -b -o cat | grep 'waiting for matching inventory'", timeout=timeout)
    # Fill a one-slot queue with a harmless GET. Only the approver's writes
    # then receive 429 with Retry-After. Withdraw the address before retry.
    flow = {"apiVersion": "flowcontrol.apiserver.k8s.io/v1", "metadata": {"name": "hold"}}
    level = dict(flow, kind="PriorityLevelConfiguration", spec={
        "type": "Limited",
        "limited": {
            "nominalConcurrencyShares": 0, "borrowingLimitPercent": 0,
            "limitResponse": {"type": "Queue", "queuing": {"queues": 1, "handSize": 1, "queueLengthLimit": 1}},
        },
    })
    schema = dict(flow, kind="FlowSchema", spec={
        "matchingPrecedence": 2,
        "priorityLevelConfiguration": {"name": "hold"},
        "rules": [{
            "subjects": [{"kind": "User", "user": {"name": "blue:next"}}],
            "nonResourceRules": [{"verbs": ["get"], "nonResourceURLs": ["/version"]}],
            "resourceRules": [{"verbs": ["update"], "apiGroups": ["certificates.k8s.io"],
                               "resources": ["certificatesigningrequests/approval"], "clusterScope": True}],
        }],
    })
    for resource in [level, schema]:
        run(f"echo '{json.dumps(resource)}' | {admin} create -f -")
    run(f"{admin} wait --for=condition=Dangling=false flowschema/hold")
    run("systemd-run --quiet $(command -v kubectl) --kubeconfig=/etc/approver get --raw /version")
    metric = f"{admin} get --raw /metrics | grep -E '^apiserver_flowcontrol_{{}}.*flow_schema=\"hold\".* 1$'"
    wait(metric.format("current_inqueue_requests"), timeout=timeout)
    run(request("previous-address", initial))
    wait("journalctl -u old-approver -b -o cat | grep -i 'previous-address: .*too many requests'", timeout=timeout)
    run(metric.format("rejected_requests_total"))
    run(f"{admin} apply -f /etc/after.json")
    run(f"{admin} delete flowschema hold")
    wait("journalctl -u old-approver -b -o cat | grep 'previous-address: waiting for matching inventory'", timeout=timeout)
    wait(f"{health} --cacert /var/lib/pki/next-serving-ca.crt", timeout=timeout)
    run(f"openssl verify -CAfile /var/lib/pki/next-serving-ca.crt -verify_ip 192.0.2.12 {serving}")
    pending("previous-address")
    west = f"{admin} --as=system:node:west --as-group=system:nodes --as-group=system:authenticated"
    dual = run(
        "printf '[req]\\nstring_mask=default\\n' >/run/req.cnf && "
        "openssl req -new -config /run/req.cnf -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -keyout /run/west.key "
        "-subj /O=system:nodes/CN=system:node:west "
        "-addext subjectAltName=DNS:west.internal,IP:192.0.2.11,IP:2001:db8::11 -out /run/west.csr && "
        "base64 -w0 /run/west.csr"
    )
    run(request("dual", dual, west))
    wait(
        f"{admin} get csr dual -o jsonpath='{{.status.certificate}}' | base64 -d | "
        "openssl verify -CAfile /var/lib/pki/next-serving-ca.crt -verify_hostname west.internal -verify_ip 2001:db8::11",
        timeout=timeout,
    )
    # Native rotation at 70–90% of a 150s certificate backdated by 5 minutes.
    wait(f"openssl verify -CAfile /var/lib/pki/next-ca.crt {client}", timeout=timedelta(seconds=135))
    trust("next-ca", "next-approver-ca")
    machine.wait_until_fails(
        f"{admin} --client-certificate=/var/lib/pki/old.pem --client-key=/var/lib/pki/old.pem get node east",
        timeout=timeout,
    )
    reconnect()

with subtest("an enrolled ServiceAccount gets only its canonical DNS and client profiles"):
    run("systemctl stop moved old-approver new-approver other-approver")
    name = "spruce.222222222222.mesh"
    other = "pine.222222222222.mesh"
    bootstrap = "kubectl --kubeconfig=/etc/bootstrap"
    enrolled = f"{admin} --client-certificate=/var/lib/pki/enrolled.crt --client-key=/var/lib/pki/enrolled.key"
    registry = f"{admin} -n idr-enrollment"
    accounts = f"{admin} -n idr-node-bootstrap"
    client_signer = "kubernetes.io/kube-apiserver-client-kubelet"
    run(f"{admin} create namespace idr-enrollment")
    run(f"{admin} create namespace idr-node-bootstrap")
    run(f"{admin} apply -f /etc/enrollment.json")
    run("systemctl restart enrollment-approver")
    run(
        f"{admin} create clusterrolebinding bootstrap --clusterrole=system:node-bootstrapper "
        f"--serviceaccount=idr-node-bootstrap:{name} --serviceaccount=idr-node-bootstrap:{other}"
    )

    def account(worker: str) -> str:
        return run(f"{accounts} create serviceaccount {worker} -o jsonpath='{{.metadata.uid}}'")

    def token(worker: str) -> None:
        run(f"umask 077; {accounts} create token {worker} > /var/lib/pki/token.new && mv /var/lib/pki/token.new /var/lib/pki/bootstrap.token")

    header: dict[str, object] = {"version": 2, "cluster": "blue"}
    versions: dict[str, str] = {}

    def put(key: str, field: str, value: dict[str, object], immutable: bool = False) -> None:
        metadata = {"name": key}
        if key in versions:
            metadata["resourceVersion"] = versions[key]
        cm = {
            "apiVersion": "v1", "kind": "ConfigMap", "metadata": metadata,
            "immutable": immutable, "data": {field: json.dumps(value)},
        }
        verb = "replace" if key in versions else "create"
        versions[key] = run(f"echo '{json.dumps(cm)}' | {registry} {verb} -f - -o jsonpath='{{.metadata.resourceVersion}}'")

    def claim(worker: str) -> dict[str, object]:
        return {**header, "nodeName": worker, "publicKey": assignments[worker]["publicKey"]}

    def publish(worker: str) -> None:
        put("workers.node." + worker, "worker.json", {**claim(worker), **assignments[worker]})

    def address_owner(ip: str, worker: str) -> None:
        put("workers.ip." + ipaddress.ip_address(ip).packed.hex(), "claim.json", claim(worker))

    def signed(worker: str, san: str = "", key: str = "/var/lib/pki/serving.key") -> str:
        extension = f"-addext subjectAltName={san}" if san else ""
        return run(
            f"openssl req -new -config /run/req.cnf -key {key} "
            f"-subj /O=system:nodes/CN=system:node:{worker} {extension} -out /run/request.csr && "
            "base64 -w0 /run/request.csr"
        )

    def client_request(label: str, worker: str, caller: str = bootstrap, san: str = "") -> None:
        run(request(label, signed(worker, san, "/run/west.key"), caller,
                    signerName=client_signer, usages=["digital signature", "client auth"]))

    def issued(label: str, ca: str) -> None:
        wait(
            f"{admin} get csr {label} -o jsonpath='{{.status.certificate}}' | base64 -d | "
            f"openssl verify -CAfile /var/lib/pki/{ca}.crt",
            timeout=timeout,
        )

    assignments: dict[str, dict[str, object]] = {
        worker: {
            "publicKey": base64.b64encode(bytes([ip]) * 32).decode(),
            "nodeIPs": [f"192.0.2.{ip}"], "state": "active",
            "bootstrapUID": account(worker), "nodeUID": None,
        }
        for worker, ip in [(name, 15), (other, 16)]
    }
    token(name)
    run("openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out /var/lib/pki/serving.key")
    dns = signed(name, f"DNS:{name}")
    run(request("bootstrap-dns", dns, bootstrap))
    logs = "journalctl -b -u enrollment-approver -o cat"
    wait(f"{logs} | grep 'bootstrap-dns: .*not found'", timeout=timeout)
    pending("bootstrap-dns")
    put("workers", "registry.json", header, immutable=True)
    assignments[other].update(state="pending", nodeIPs=["192.0.2.11"])
    for worker in [name, other]:
        raw_key = base64.b64decode(str(assignments[worker]["publicKey"]))
        key_id = base64.b32encode(hashlib.sha256(raw_key).digest()).decode().rstrip("=").lower()
        put("workers.key." + key_id, "claim.json", claim(worker), immutable=True)
        publish(worker)
    # A conflicting claim blocks dynamic issuance. A pending claim must
    # also prevent the static approver from signing the same worker IP.
    address_owner("192.0.2.15", other)
    address_owner("192.0.2.11", other)
    run(request("mixed-west", dual, west))
    wait(f"{logs} | grep 'bootstrap-dns: .*conflicting enrollment address'", timeout=timeout)
    wait(f"{logs} | grep 'mixed-west: .*conflicting enrollment address'", timeout=timeout)
    pending("bootstrap-dns")
    pending("mixed-west")
    address_owner("192.0.2.16", other)
    assignments[other].update(state="active", nodeIPs=["192.0.2.16"])
    publish(other)
    address_owner("192.0.2.15", name)
    issued("bootstrap-dns", "serving-ca")
    issued("mixed-west", "serving-ca")
    run(f"{enrolled} get cm -n idr-enrollment workers")
    machine.fail(f"{enrolled} get cm -n idr-enrollment")
    machine.fail(f"{enrolled} get cm -n default kube-root-ca.crt")
    machine.fail(f"{enrolled} auth can-i update configmaps/workers -n idr-enrollment")
    machine.fail(f"{bootstrap} get cm -n idr-enrollment workers")
    run(
        f"{admin} get csr bootstrap-dns -o jsonpath='{{.status.certificate}}' | base64 -d > /var/lib/pki/serving.crt"
    )
    run(request("request-ip", signed(name, f"DNS:{name},IP:192.0.2.15"), bootstrap))
    run(request("peer-dns", signed(name, f"DNS:{other}"), bootstrap))
    client_request("peer-client", other)
    client_request("client-san", name, san=f"DNS:{name}")
    run("ip addr add 192.0.2.15/32 dev lo && systemctl start enrolled")
    pair = f"/var/lib/{name}-pki/kubelet-client-current.pem"
    wait(f"openssl verify -CAfile /var/lib/pki/node-ca.crt {pair}", timeout=timeout)
    wait(f"{admin} get lease -n kube-node-lease {name}", timeout=timeout)
    wait(
        f"curl -fsS --resolve {name}:10250:192.0.2.15 --cacert /var/lib/pki/serving-ca.crt "
        f"--cert /var/lib/pki/admin.crt --key /var/lib/pki/admin.key https://{name}:10250/healthz",
        timeout=timeout,
    )
    member = f"{admin} --client-certificate={pair} --client-key={pair}"
    assignments[name]["nodeUID"] = run(f"{admin} get node {name} -o jsonpath='{{.metadata.uid}}'")
    publish(name)
    run(f"{enrolled} get node {name}")
    machine.fail(f"{enrolled} get nodes")
    run(request("node-dns", dns, member))
    client_request("renew", name, member)
    issued("renew", "node-ca")

    run(f"{accounts} delete sa {name}")
    assert account(name) != assignments[name]["bootstrapUID"]
    token(name)
    run(request("wrong-uid", dns, bootstrap))
    client_request("recreated", name)
    token(other)
    client_request("other-client", other)
    run(request("other-dns", signed(other, f"DNS:{other}"), bootstrap))
    issued("other-client", "node-ca")
    issued("other-dns", "serving-ca")
    pending("wrong-uid")
    pending("recreated")
    run("systemctl stop enrolled")
    assignments[name]["state"] = "retired"
    publish(name)
    assignments[other]["nodeIPs"] = assignments[name]["nodeIPs"]
    address_owner("192.0.2.15", other)
    own_key = assignments[other]["publicKey"]
    assignments[other]["publicKey"] = assignments[name]["publicKey"]
    publish(other)
    client_request("second", other)
    wait(f"{logs} | grep 'second: .*conflicting enrollment'", timeout=timeout)
    pending("second")
    assignments[other]["publicKey"] = own_key
    publish(other)
    issued("second", "node-ca")
    run(f"{admin} get csr second -o jsonpath='{{.status.certificate}}' | base64 -d > /run/second.crt")
    second = f"{admin} --client-certificate=/run/second.crt --client-key=/run/west.key"
    obj = {"apiVersion": "v1", "kind": "Node", "metadata": {"name": other}}
    register = f"echo '{json.dumps(obj)}' | {admin} create -f - -o jsonpath='{{.metadata.uid}}'"
    assignments[other]["nodeUID"] = run(register)
    publish(other)
    client_request("retired", name, member)
    client_request("still-active", other, second)
    other_dns = signed(other, f"DNS:{other}")
    run(request("second-dns", other_dns, bootstrap))
    issued("still-active", "node-ca")
    issued("second-dns", "serving-ca")
    for refused in ["request-ip", "peer-dns", "peer-client", "client-san", "node-dns", "retired"]:
        pending(refused)

with subtest("a bound worker cannot renew or bootstrap against a missing or replaced Node"):
    def refused_node(label: str) -> None:
        wait(f"{logs} | grep '{label}: no matching live Node'", timeout=timeout)
        pending(label)

    run(f"{admin} delete node {other}")
    client_request("missing-node", other, second)
    refused_node("missing-node")
    assert run(register) != assignments[other]["nodeUID"]
    client_request("replaced-renewal", other, second)
    client_request("replaced-bootstrap", other)
    run(request("replaced-serving", other_dns, bootstrap))
    for label in ["replaced-renewal", "replaced-bootstrap", "replaced-serving"]:
        refused_node(label)

with subtest("a preissued pair works without a signer or retained state"):
    run("systemctl stop signer enrollment-approver")
    run("rm /var/lib/pki/*-ca.key && mv /var/lib/east-pki /var/lib/retired")
    trust("external-ca")
    run("systemctl start external")
    wait(f"{health} --cacert /var/lib/pki/external-ca.crt", timeout=timeout)
    reconnect()
    assert uid == run(f"{admin} get node east -o jsonpath='{{.metadata.uid}}'")
    machine.fail(f"test -e {client} -o -e {serving}")

with subtest("a running preissued worker picks up both replacement leaves"):
    invocation = "systemctl show external -p InvocationID --value"
    before = run(invocation)
    trust("external-ca", "fresh-ca")
    for name in ["east", "external"]:
        run(f"cd /var/lib/pki && mv {name}-new.key {name}.key && mv {name}-new.crt {name}.crt")
    wait(f"{health} --cacert /var/lib/pki/fresh-ca.crt", timeout=timeout)
    machine.fail(f"{health} --cacert /var/lib/pki/external-ca.crt")
    trust("fresh-ca")
    reconnect()
    assert run(invocation) == before
