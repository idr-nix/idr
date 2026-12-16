import base64
import hashlib
import json
import shlex
from datetime import timedelta

from test_driver.machine import QemuMachine

admin = "kubectl --kubeconfig=/etc/admin"
grants = "/etc/bootstrap/enrollment/grants.json"
ledger = admin + " -n idr-enrollment"
state = "/var/lib/idr-kubernetes-node/pool/enrollment"
identity = "/run/pool/identity.json"
read_binding = "$(cat /etc/read-binding)"
timeout = timedelta(seconds=60)
run = alpha.succeed


def provision() -> tuple[str, str]:
    alpha.wait_for_unit("db")
    run("install -d -m 0711 /var/lib/pki")
    for issuer in ("ca", "clients", "nodes", "servers"):
        run(
            "cd /var/lib/pki && openssl req -x509 -noenc -newkey ec "
            "-pkeyopt ec_paramgen_curve:P-256 -addext basicConstraints=critical,CA:TRUE "
            f"-subj /CN={issuer} -keyout {issuer}.key -out {issuer}.crt"
        )
    for service, subject in {
        "admin": "operator/O=system:masters",
        "manager": "system:kube-controller-manager",
        "registrar": "blue:registrar",
        "reader": "blue:reader",
        "approver": "blue:approver",
        "listener": "registrar",
        "api": "api",
    }.items():
        server = service in ("listener", "api")
        ca = "ca" if server else "clients"
        ext = (
            "serverAuth -addext subjectAltName=DNS:eeeeeeeeeeee.mesh"
            if server else "clientAuth"
        )
        run(
            "cd /var/lib/pki && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
            f"-CA {ca}.crt -CAkey {ca}.key -subj /CN={subject} -addext extendedKeyUsage={ext} "
            f"-keyout {service}.key -out {service}.crt"
        )
    run(
        "cd /var/lib/pki && cp ca.crt ca.pem && cat clients.crt nodes.crt > clients.pem && "
        "openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out jwt.key && "
        "openssl pkey -in jwt.key -pubout -out jwt.pub && "
        "chmod 0440 registrar.* listener.* reader.* approver.* && "
        "systemd-tmpfiles --create --prefix=/var/lib/pki && systemctl start api"
    )
    # The API uses its own database. The mesh needs its grants only
    # when the workers start to contact the registrar.
    alpha.wait_until_succeeds(admin + " get --raw /readyz", timeout=timeout)
    alpha.wait_for_unit("idr-etcd-rbac-main")
    run(admin + " create clusterrole idr:test-agent --verb=get --resource=services")
    run(admin + " create clusterrole idr:test-legacy --verb=get --resource=services,namespaces")
    initial = admin + " create -f /etc/bootstrap/enrollment/new/"
    run(initial + "namespace.json")
    run(initial + "registry.json")
    alpha.fail(initial + "registry.json")
    run("systemctl stop reg other")
    run(f"{admin} apply -f /etc/legacy/enrollment/grants.json")
    run(admin + " apply -f /etc/grants.json")
    # As after a restore that predates a revoked worker, a Node under
    # that name may exist even though there is no registry record for it.
    orphan = {"apiVersion": "v1", "kind": "Node", "metadata": {"name": "revoked.444444444444.mesh"}}
    run(f"echo {shlex.quote(json.dumps(orphan))} | {admin} create -f -")
    run(admin + " apply -f /etc/bootstrap/enrollment/admission.json")
    run("systemctl restart legacy approve signer")
    alpha.fail("kubectl --kubeconfig=/etc/registrar get secrets -A")
    alpha.fail("kubectl --kubeconfig=/etc/registrar get csr")
    return run("base64 -w0 /var/lib/pki/ca.pem").strip(), run("base64 -w0 /var/lib/pki/servers.crt").strip()


def network(vm: QemuMachine, number: int) -> None:
    vm.wait_for_unit("multi-user.target")
    vm.succeed(
        "ip link set eth1 down && "
        f"ip link set eth1 address 52:54:00:12:01:{number:02x} && ip link set eth1 up && "
        f"ip addr replace 192.168.1.{number}/24 dev eth1"
    )


def copy_of_beta(name: str) -> QemuMachine:
    vm = create_machine(beta.start_command._cmd, name=name)
    # The driver stops only these when the script fails.
    machines_qemu.append(vm)
    return vm


def give_trust(vm: QemuMachine) -> None:
    vm.succeed(
        "install -d /var/lib/pki && "
        f"echo {trust} | base64 -d > /var/lib/pki/ca.pem && echo {servers} | base64 -d > /var/lib/pki/servers.pem && "
        "systemctl restart --no-block pool"
    )


def inside(command: str) -> str:
    return "nsenter -t $(systemctl show pool -p MainPID --value) -m -n -- " + command


def worker(vm: QemuMachine) -> dict:
    vm.wait_for_file(identity, timeout=timeout)
    return json.loads(vm.succeed("cat " + identity))


def start_node(vm: QemuMachine, info: dict) -> None:
    vm.succeed(
        f"nsenter --net=/run/idr-mesh-netns/pool/namespace ip addr add {info['nodeIPs'][0]}/32 dev lo && "
        "systemctl start node"
    )


def binding_of(vm: QemuMachine, info: dict) -> dict:
    vm.wait_until_succeeds(f"test -s {state}/agent/token", timeout=timeout)
    binding = json.loads(vm.succeed(f"cat {state}/binding.json"))
    assert binding == json.loads(run(f"{read_binding} {info['nodeName']}"))
    assert binding["nodeUID"] == run(admin + " get node " + info["nodeName"] + " -o jsonpath={.metadata.uid}")
    return binding


def registry() -> dict:
    records = run(ledger + """ get cm -o json | jq -c '[.items[].data["worker.json"] // empty | fromjson]'""")
    return {w["nodeName"]: w for w in json.loads(records)}


def stop_control_plane() -> None:
    # Break the live watches too, without waiting for graceful API shutdown.
    run("systemctl stop reg other approve signer && systemctl kill -s SIGKILL api && systemctl stop api")


def start_control_plane() -> None:
    run("systemctl start api reg other")
    alpha.wait_until_succeeds(admin + " get --raw /readyz", timeout=timeout)
    run("systemctl start approve signer")


def deploy_lists(**lists: str) -> None:
    """Deploy the registrar with the listed workers, which the fixture cannot name."""
    edit = "sed" + "".join(f" -e s/{key}.444444444444.mesh/{node}/g" for key, node in lists.items())
    run(f"{edit} {grants} | {admin} apply -f -")
    for unit in ("reg", "other"):
        configured = run(f"systemctl cat {unit} | grep -o '/nix/store/[^\" ]*-registrar.json' | head -1").strip()
        run(f"{edit} {configured} > /run/{unit}.json")
        run(f"mkdir -p /run/systemd/system/{unit}.service.d && "
            f"printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/idr-kubernetes-enrollment serve /run/{unit}.json\\n' "
            f"> /run/systemd/system/{unit}.service.d/retired.conf")
    run("systemctl daemon-reload && systemctl restart reg other")


def await_retirement(node: str) -> None:
    alpha.wait_until_succeeds(f"{ledger} get cm workers.node.{node} -o jsonpath='{{.data.worker\\.json}}' | jq -e '.state == \"retired\"'", timeout=timeout)
    alpha.wait_until_fails(f"{admin} get node {node}", timeout=timeout)
    for namespace in ("idr-node-bootstrap", "idr-node-agents"):
        alpha.wait_until_fails(f"{admin} -n {namespace} get serviceaccount {node}", timeout=timeout)


def peers(vm: QemuMachine) -> None:
    vm.succeed(inside("kubectl --kubeconfig=/etc/bootstrap get csr"))
    vm.fail(inside("kubectl --kubeconfig=/etc/bootstrap get service kubernetes"))
    vm.succeed(inside("kubectl --kubeconfig=/etc/agent get service kubernetes"))
    vm.fail(inside("kubectl --kubeconfig=/etc/agent get csr"))
    for credential in ("bootstrap", "agent"):
        vm.fail(inside(f"kubectl --kubeconfig=/etc/{credential} get secrets -A"))
        vm.fail(inside(f"kubectl --kubeconfig=/etc/{credential} get cm workers -n idr-enrollment"))


def current_serving(vm: QemuMachine, expected: str) -> None:
    vm.wait_until_succeeds(
        "test \"$(" + inside("openssl s_client -connect 127.0.0.1:10250 </dev/null 2>/dev/null")
        + " | openssl x509 -noout -serial)\" = " + expected,
        timeout=timeout,
    )


with subtest("fresh dual-stack workers cannot reserve under an IPv6-only policy"):
    start_all()
    clone = copy_of_beta("clone")
    clone.start()
    trust, servers = provision()
    network(beta, 2)
    network(clone, 3)
    give_trust(beta)
    give_trust(clone)
    for vm in (beta, clone):
        vm.wait_until_succeeds("journalctl -b -u pool | grep 'registrar returned 403'", timeout=timeout)
        vm.fail(f"test -e {state}/assignment.json")
    run("journalctl -b -u legacy | grep 'address families do not match'")
    alpha.wait_until_succeeds(
        "journalctl -b -u legacy | grep 'no worker record' && "
        "grep -x 'idr_kubernetes_registrar_revocations_pending 1' /run/legacy/metrics.prom", timeout=timeout
    )
    run(admin + " delete node revoked.444444444444.mesh")
    run(ledger + """ get cm -o json | jq -e 'all(.items[]; .metadata.name | startswith("workers.") | not)'""")
    run(admin + """ -n idr-node-bootstrap get sa -o json | jq -e 'all(.items[]; .metadata.name | endswith(".mesh") | not)'""")
    owners = [vm.succeed(f"sha256sum {state}/owner.json") for vm in (beta, clone)]

with subtest("identical worker images retry concurrently before either Node exists"):
    run("systemctl stop legacy")
    run(f"{admin} delete clusterrolebinding idr:idr-node-agents")
    run(f"{admin} apply -f {grants}")
    run("systemctl start reg other")
    first = worker(beta)
    second = worker(clone)
    assert owners == [vm.succeed(f"sha256sum {state}/owner.json") for vm in (beta, clone)]
    assert beta.succeed("readlink /run/current-system") == clone.succeed("readlink /run/current-system")
    assert first["nodeName"] != second["nodeName"]
    assert {first["nodeIPs"][0], second["nodeIPs"][0]} == {"172.22.0.1", "172.22.0.2"}
    assert first["nodeIPs"][1] != second["nodeIPs"][1]
    name, other = first["nodeName"], second["nodeName"]
    records = registry()
    assert records[name]["publicKey"] != records[other]["publicKey"]
    assert records[name]["nodeUID"] is None
    alpha.fail(f"{read_binding} {name}")
    beta.fail(f"test -e {state}/agent/token")
    san = beta.succeed(f"openssl x509 -in {state}/serving/pair.pem -noout -ext subjectAltName")
    assert san.strip().splitlines()[-1].strip() == "DNS:" + name
    serial = beta.succeed(f"openssl x509 -in {state}/serving/pair.pem -noout -serial").strip()

with subtest("outstanding bindings fit even with more than a MiB of registry data"):
    # Pad real records with JSON whitespace instead of thousands of synthetic VMs.
    for node in (name, other):
        run(f"{ledger} get cm workers.node.{node} -o json | "
            """jq '.data["worker.json"] += (" " * 540000)' | """
            f"{ledger} replace -f -")

with subtest("native kubelet registration, isolated credentials and drain proof"):
    start_node(beta, first)
    start_node(clone, second)
    bound = binding_of(beta, first)
    other_binding = binding_of(clone, second)
    current_serving(beta, serial)
    peers(beta)
    beta.succeed(f"test $(stat -c %a:%U {state}/agent) = 700:root && test $(ls {state}/agent) = token")
    raw = base64.b64decode(bound["publicKey"])
    der = base64.b64encode(bytes.fromhex("302a300506032b6570032100") + raw).decode()
    beta.succeed(
        f"echo {der} | base64 -d > /run/key.der && "
        "printf challenge | $(cat /etc/sign) | base64 -d > /run/signature && "
        "printf 'idr-kubernetes-drain-v1\\0challenge' > /run/challenge && "
        "openssl pkeyutl -verify -rawin -pubin -keyform der -inkey /run/key.der "
        "-sigfile /run/signature -in /run/challenge"
    )
    for cred in ("bootstrap", "agent"):
        beta.succeed(f"cp {state}/{cred}/token /run/{cred}.old")
    beta.succeed("systemctl restart pool-enrollment")
    for cred in ("bootstrap", "agent"):
        beta.wait_until_succeeds(f"! cmp -s {state}/{cred}/token /run/{cred}.old", timeout=timeout)
    peers(beta)
    for credential in ("API tokens", "HTTPS certificate"):
        beta.wait_until_succeeds(
            f"grep -F 'idr_kubernetes_enrollment_credential_expiry_seconds{{credential=\"{credential}\"}}' "
            "/run/pool-enrollment/metrics.prom",
            timeout=timeout,
        )

with subtest("a different key cannot reclaim the same live name"):
    program, action, settings = shlex.split(beta.succeed("cat /etc/prepare"))
    beta.succeed(f"jq '.state=\"/run/pool/refused\"' {settings} > /run/pool/refused.json")
    refused = beta.fail(inside(f"{program} {action} /run/pool/refused.json 2>&1"))
    assert "403" in refused, refused
    assert registry()[name]["publicKey"] == bound["publicKey"]

with subtest("one registrar handles simultaneous bound renewals within the request deadline"):
    # Four RBAC reads per request. The default client bucket cannot serve
    # this burst within 20 seconds. Pin the same replica for every request.
    registrar = run("nsenter --net=/run/idr-mesh-netns/reg/namespace ip -j -6 addr show dev idr-mesh scope global | jq -r '.[0].addr_info[0].local'").strip()
    batch = "/run/pool/renewals"
    beta.succeed(
        f"install -d -m700 {batch} && cd {batch} && "
        "for i in $(seq 1 24); do "
        "install -d -m700 $i $i/serving; "
        f"ln -s {state}/owner.json $i/owner.json; "
        f"ln -s {state}/serving/pair.pem $i/serving/pair.pem; "
        f"jq --arg dir {batch}/$i '.state=$dir | .registrar.server=\"https://[{registrar}]:9443\" "
        f"| .registrar.tlsServerName=\"eeeeeeeeeeee.mesh\"' {settings} > $i.json; done"
    )
    beta.succeed(inside(f"xargs -P24 -n1 {program} {action}") + f" < <(printf '%s\\n' {batch}/*.json) >/dev/null")
    beta.succeed(f"test $(find {batch} -path '*/agent/token' -size +0c | wc -l) -eq 24 && rm -r {batch}")
    alpha.wait_until_succeeds(
        "grep 'idr_kubernetes_registrar_requests_total{result=\"issued\"} [1-9]' /run/reg/metrics.prom", timeout=timeout
    )

with subtest("after a forced replacement of its authority a worker replaces an unexpired leaf and an unusable token by itself"):
    # Hold renewal, so that the worker keeps its leaf of the old authority.
    beta.succeed("systemctl stop pool-enrollment")
    run(
        "cd /var/lib/pki && mv servers.crt former.crt && "
        "openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        "-addext basicConstraints=critical,CA:TRUE -subj /CN=next-servers "
        "-keyout servers.key -out servers.crt && systemctl restart signer"
    )
    servers = run("base64 -w0 /var/lib/pki/servers.crt").strip()
    pair = f"{state}/serving/pair.pem"
    check = f"openssl verify -CAfile /var/lib/pki/servers.pem -verify_hostname {name} {pair}"
    beta.succeed(f"openssl x509 -noout -checkend 0 -in {pair} && printf expired > {state}/bootstrap/token")
    beta.fail(inside("kubectl --kubeconfig=/etc/bootstrap get csr"))
    # The deployment of the new bundle, which restarts the renewal.
    for vm in (beta, clone):
        vm.succeed(f"echo {servers} | base64 -d > /var/lib/pki/servers.pem && systemctl restart pool-enrollment")
    beta.wait_until_succeeds(check, timeout=timeout)
    beta.succeed("journalctl -b -u pool-enrollment | grep -F 'No deployed authority backs the HTTPS certificate'")
    assert json.loads(beta.succeed(f"cat {state}/binding.json")) == bound
    serial = beta.succeed(f"openssl x509 -in {pair} -noout -serial").strip()
    current_serving(beta, serial)
    peers(beta)

with subtest("the same worker boots from disk while both registrars and the API are down"):
    lease = f"{admin} -n kube-node-lease get lease {name} -o jsonpath={{.spec.renewTime}}"
    previous = run(lease)
    stop_control_plane()
    beta.fail("systemctl reload pool-enrollment")
    current_serving(beta, serial)
    beta.shutdown()
    beta.start()
    third = copy_of_beta("third")
    third.start()
    network(beta, 2)
    beta.succeed("systemctl start --no-block pool")
    assert worker(beta) == first
    assert json.loads(beta.succeed(f"cat {state}/binding.json")) == bound
    start_control_plane()
    start_node(beta, first)
    assert binding_of(beta, first) == bound

with subtest("a stolen machine loses its registration and a closed pool refuses an earlier mesh instance"):
    run("systemctl stop reg other")
    run(f"{admin} apply -f /etc/closed/enrollment/grants.json")
    run("systemctl start closed")
    seen = "/run/idr-mesh-agent/peers/closed.json"

    def present(instance: str) -> str:
        return f"jq -e 'any(.state.peers[]; .instanceName == \"{instance}\" and .registrationPresent)' {seen}"

    def lost(instance: str) -> str:
        return f"jq -e 'any(.state.peers[]; .instanceName == \"{instance}\" and (.registrationPresent | not))' {seen}"

    kept, stolen = name.split(".")[0], other.split(".")[0]
    # The third machine has a mesh registration but cannot yet contact
    # the registrar over HTTPS. Let its registration lapse before it tries.
    network(third, 4)
    third.wait_for_file(f"{state}/owner.json", timeout=timeout)
    early = third.succeed(f"jq -r .nodeName {state}/owner.json").strip().split(".")[0]
    alpha.wait_until_succeeds(" && ".join(map(present, (kept, stolen, early))), timeout=timeout)
    third.wait_until_succeeds(
        "jq -e 'any(.state.peers[]; .serviceId == \"eeeeeeeeeeee\" and .readiness.state == \"ready\")' "
        "/run/idr-mesh-agent/peers/pool.json", timeout=timeout
    )
    # Machines of the pool share the etcd user of their configuration. The
    # rotation reaches the RBAC host and only the trusted worker.
    secret = "/run/mesh-test-secrets/etcd-password-mesh-beta"
    for vm in (alpha, beta):
        vm.succeed(f"cp {secret} /run/etcd-password && printf %s rotated > {secret}")
    run("systemctl restart idr-etcd-rbac-main.service")
    alpha.wait_until_succeeds(lost(stolen) + " && " + lost(early) + " && " + present(kept), timeout=timeout)
    give_trust(third)
    beta.wait_until_succeeds("systemctl reload pool-enrollment", timeout=timeout)
    alpha.wait_until_succeeds(f"journalctl -b -u closed | grep -F 'pool closed to new workers: {early}.'", timeout=timeout)
    third.fail(f"test -e {state}/bootstrap/token")
    assert set(registry()) == {name, other}
    # Reopen this test pool with its original password for the address takeover.
    for vm in (alpha, beta):
        vm.succeed(f"cp /run/etcd-password {secret}")
    run("systemctl restart idr-etcd-rbac-main.service")
    run("systemctl stop closed")
    run(f"{admin} apply -f {grants}")
    run("systemctl start reg other")
    beta.wait_until_succeeds("systemctl reload pool-enrollment", timeout=timeout)

with subtest("lost workers reserve addresses until the registrar retires them"):
    clone.shutdown()
    alpha.wait_until_succeeds(
        "journalctl -b -u reg -u other | grep 'pool exhausted'", timeout=timeout
    )
    third.fail("test -e " + identity)
    third.succeed("systemctl stop pool")
    assert registry()[other]["state"] == "active"
    # As the drain controller does, which this check does not run.
    run(f"{admin} annotate node {other} idr.io/retired=test")
    # The registrar watches the Lease for its duration, 40 seconds otherwise.
    run(f"{admin} -n kube-node-lease patch lease {other} --type=merge -p '{{\"spec\":{{\"leaseDurationSeconds\":5}}}}'")
    deploy_lists(retired=other)
    await_retirement(other)
    alpha.fail(f"{read_binding} {other}")
    # Hold address takeover between reservation and commit. The registrar
    # can create records, but cannot replace the retired owner's claim.
    patch = [{"op": "replace", "path": "/rules/0/verbs", "value": ["get", "create"]}]
    run(f"{ledger} patch role idr:worker-registrar --type=json -p '{json.dumps(patch)}'")
    alpha.wait_until_fails("kubectl --kubeconfig=/etc/registrar auth can-i update cm -n idr-enrollment", timeout=timeout)
    third.succeed("systemctl start --no-block pool")
    alpha.wait_until_succeeds(
        "journalctl -b -u reg -u other | grep 'cannot update resource.*configmaps'", timeout=timeout
    )
    pending, = [w for w in registry().values() if w["state"] == "pending"]
    third.fail(f"test -s {state}/bootstrap/token")
    run(f"{admin} apply -f {grants}")
    newer = worker(third)
    assert registry()[newer["nodeName"]]["publicKey"] == pending["publicKey"]
    assert newer["nodeName"] not in (name, other)
    assert newer["nodeIPs"][0] == second["nodeIPs"][0]
    assert registry()[other]["state"] == "retired"
    retired_key = hashlib.sha256(base64.b64decode(other_binding["publicKey"])).digest()
    key_id = base64.b32encode(retired_key).decode().rstrip("=").lower()
    reserved = json.loads(run(f"{ledger} get cm workers.key.{key_id} -o json"))
    assert reserved["immutable"] and json.loads(reserved["data"]["claim.json"])["nodeName"] == other
    start_node(third, newer)
    binding_of(third, newer)

with subtest("a revoked worker loses its Node while it runs and cannot come back"):
    revoked = newer["nodeName"]
    refusal = "This worker is revoked"
    certificate = "/var/lib/node-pki/kubelet-client-current.pem"
    as_node = inside(
        "kubectl --server=https://eeeeeeeeeeee.mesh:6443 --certificate-authority=/var/lib/pki/ca.pem "
        f"--client-certificate={certificate} --client-key={certificate}"
    )

    def create(manifest: dict, client: str, options: str = "") -> str:
        return f"echo {shlex.quote(json.dumps(manifest))} | {client} create {options} -f - 2>&1"

    # The API accepts from a node only a request for its own name, which is
    # too long for openssl's limit of 64. So this repeats its kubelet's request.
    def certificate_request(node: str) -> dict:
        made = json.loads(run(f"{admin} get csr -o json"))["items"]
        spec = next(
            csr["spec"] for csr in made
            if csr["spec"]["signerName"] == "kubernetes.io/kube-apiserver-client-kubelet"
            and csr["spec"]["username"].endswith(":" + node)
        )
        return {
            "apiVersion": "certificates.k8s.io/v1",
            "kind": "CertificateSigningRequest",
            "metadata": {"name": "test"},
            "spec": {key: spec[key] for key in ("request", "signerName", "usages")},
        }

    stolen_node = {"apiVersion": "v1", "kind": "Node", "metadata": {"name": revoked}}
    # Its kubelet still renews the Lease. The registrar's part of the
    # deployment comes before bootstrap's, which installs the policy.
    deploy_lists(retired=other, revoked=revoked)
    await_retirement(revoked)
    third.succeed("systemctl is-active node")
    third.wait_until_fails(inside("kubectl --kubeconfig=/etc/bootstrap get csr"), timeout=timeout)
    # Its credentials stay unrenewed for good, which is no alert.
    metrics = "/run/pool-enrollment/metrics.prom"
    third.succeed(f"grep 'credential_expiry_seconds{{' {metrics}", "systemctl restart pool-enrollment")
    third.wait_until_fails(f"grep 'credential_expiry_seconds{{' {metrics}", timeout=timeout)
    third.succeed(f"grep -x 'idr_kubernetes_enrollment_renewal_failures_total [1-9][0-9]*' {metrics}")
    third.succeed(create(stolen_node, as_node))
    run(f"sed s/revoked.444444444444.mesh/{revoked}/g /etc/bootstrap/enrollment/admission.json | {admin} apply -f -")
    # The API server takes a moment to enforce it.
    alpha.wait_until_succeeds(
        f"({create(stolen_node, admin, '--dry-run=server')} || true) | grep '{refusal}'", timeout=timeout
    )
    alpha.wait_until_fails(f"{admin} get node {revoked}", timeout=timeout)
    run(f"journalctl -b -u reg -u other | grep 'revoked worker {revoked} registered a Node again'")
    for manifest in (stolen_node, certificate_request(revoked)):
        output = third.fail(create(manifest, as_node))
        assert refusal in output, output
    beta.succeed(create(certificate_request(name), as_node, "--dry-run=server"))
    alpha.wait_until_succeeds("grep -x 'idr_kubernetes_registrar_retirements{state=\"pending\"} 0' /run/reg/metrics.prom", timeout=timeout)
    for unit in ("reg", "other"):
        alpha.wait_until_succeeds(
            f"grep -x 'idr_kubernetes_registrar_revocations_pending 0' /run/{unit}/metrics.prom && "
            f"grep '^idr_kubernetes_registrar_cpu_seconds_total ' /run/{unit}/metrics.prom",
            timeout=timeout,
        )
    third.shutdown()

with subtest("the returning worker renews its Lease and live serving certificate"):
    alpha.wait_until_succeeds(
        f'now=$({lease}) && test -n "$now" && test "$now" != "{previous}"', timeout=timeout
    )
    beta.wait_until_succeeds(
        f"test \"$(openssl x509 -in {pair} -noout -serial)\" != {serial}",
        timeout=timedelta(seconds=130),
    )
    current_serving(beta, beta.succeed(f"openssl x509 -in {pair} -noout -serial").strip())
    peers(beta)

with subtest("agent grant rollover and adding a pool preserve existing workers"):
    # Another policy, as between the deployments of bootstrap and the registrar
    run(f"{admin} annotate --overwrite clusterrole idr:worker-registrar idr-policy-sha256=other")
    beta.succeed("systemctl reload pool-enrollment")
    # As bootstrap does, since the role of a binding never changes
    unbind = f"{admin} delete clusterrolebinding idr:idr-node-agents"
    run(unbind)
    beta.fail("systemctl reload pool-enrollment")
    run(f"{admin} apply -f /etc/legacy/enrollment/grants.json")
    # The live binding differs from the registrar's. Only bootstrap's
    # declaration of that exact grant can authorize it.
    beta.wait_until_succeeds("systemctl reload pool-enrollment", timeout=timeout)
    run(f"{admin} annotate clusterrole idr:worker-registrar idr-agent-grant-")
    beta.fail("systemctl reload pool-enrollment")
    run("journalctl -b -u reg -u other | grep 'agent role is not declared'")
    run(f"{admin} apply -f /etc/legacy/enrollment/grants.json")
    run("systemctl stop reg other")
    run("systemctl start legacy")
    beta.succeed("systemctl start v6")
    beta.wait_for_file("/run/v6/identity.json", timeout=timeout)
    v6 = json.loads(beta.succeed("cat /run/v6/identity.json"))
    assert len(v6["nodeIPs"]) == 1 and ":" in v6["nodeIPs"][0]
    namespaces = inside("kubectl --kubeconfig=/etc/agent get namespace default")
    beta.wait_until_succeeds(namespaces, timeout=timeout)
    run(unbind)
    run(f"{admin} apply -f {grants}")
    beta.wait_until_succeeds("systemctl reload pool-enrollment", timeout=timeout)
    run("systemctl stop legacy")
    run("systemctl start reg other")
    beta.wait_until_fails(namespaces, timeout=timeout)
    beta.wait_until_succeeds("systemctl reload v6-enrollment", timeout=timeout)
    assert registry()[v6["nodeName"]]["nodeIPs"] == v6["nodeIPs"]
    peers(beta)

with subtest("lost registry storage requires restoration"):
    refused = alpha.fail(ledger + " delete cm workers 2>&1")
    assert "Restore it with etcd" in refused, refused
    # Admission sees no name for the items of a collection delete.
    collection = alpha.fail(admin + " delete --raw '/api/v1/namespaces/idr-enrollment/configmaps?dryRun=All' 2>&1")
    assert "Restore it with etcd" in collection, collection
    alpha.fail(admin + " delete namespace idr-enrollment --dry-run=server")
    header = ledger + " get cm workers -o jsonpath={.metadata.uid}"
    original = run(header)
    run("etcdctl --endpoints=http://127.0.0.1:3379 snapshot save /run/cluster.db")
    run(admin + " delete validatingadmissionpolicybinding idr-worker-registry-idr-enrollment")
    alpha.wait_until_succeeds(ledger + " delete cm workers", timeout=timeout)
    run(f"{admin} apply -f {grants}")
    beta.fail("systemctl reload v6-enrollment")
    beta.fail("systemctl reload pool-enrollment")
    alpha.fail(ledger + " get cm workers")

with subtest("a running kubelet keeps its identity and its agent token renews across an etcd restore"):
    invocation = "systemctl show node -p InvocationID --value"
    running = beta.succeed(invocation).strip()
    beta.succeed(f"cp {state}/agent/token /run/before-restore")
    stop_control_plane()
    run(
        "systemctl stop db && mv /var/lib/kube-etcd /var/lib/lost && "
        "etcdutl snapshot restore /run/cluster.db --data-dir=/var/lib/kube-etcd "
        "--initial-advertise-peer-urls=http://127.0.0.1:3380 --initial-cluster=default=http://127.0.0.1:3380 "
        "--bump-revision=1000000 --mark-compacted && systemctl start db"
    )
    start_control_plane()
    assert original and run(header) == original
    heartbeat = run(lease)
    beta.wait_until_succeeds("systemctl reload pool-enrollment", timeout=timeout)
    beta.succeed(f"test -s {state}/agent/token && ! cmp -s {state}/agent/token /run/before-restore")
    assert binding_of(beta, first) == bound
    beta.wait_until_succeeds("systemctl reload v6-enrollment", timeout=timeout)
    peers(beta)
    alpha.wait_until_succeeds(
        f'now=$({lease}) && test -n "$now" && test "$now" != "{heartbeat}"', timeout=timeout
    )
    assert running and beta.succeed(invocation).strip() == running

with subtest("recreated Nodes never inherit the binding or the Node-bound token"):
    beta.succeed("systemctl stop node pool-enrollment")
    run(f"{admin} delete node {name}")
    run(f"echo '{{\"apiVersion\":\"v1\",\"kind\":\"Node\",\"metadata\":{{\"name\":\"{name}\"}}}}' | {admin} create -f -")
    beta.wait_until_fails(inside("kubectl --kubeconfig=/etc/agent get service kubernetes"), timeout=timeout)
    beta.succeed(f"mv {state}/assignment.json {state}/previous")
    assert "403" in beta.fail(inside("$(cat /etc/prepare) 2>&1"))
    assert registry()[name]["nodeUID"] == bound["nodeUID"]

with subtest("the operator can retire the original worker and leave the new Node alone"):
    replacement = run(f"{admin} get node {name} -o jsonpath='{{.metadata.uid}}'")
    assert replacement and replacement != bound["nodeUID"]
    manual = f"idr-retire-reg /etc/admin {name}"
    run(manual, manual)
    assert registry()[name]["state"] == "retired"
    assert run(f"{admin} get node {name} -o jsonpath='{{.metadata.uid}}'") == replacement
    for ns in ("idr-node-bootstrap", "idr-node-agents"):
        alpha.fail(f"{admin} -n {ns} get serviceaccount {name}")

with subtest("a forced credential replacement removes both absent and registered links"):
    target = "/run/idr-mesh-agent/peers/reg.json"
    peers_of_pool = "jq -e '[.state.peers[] | select(.serviceId == \"444444444444\")] | "
    live = v6["nodeName"].split(".")[0]
    alpha.wait_until_succeeds(peers_of_pool + f'any(.instanceName == "{live}" and .registrationPresent) and any(.registrationPresent | not)\' {target}', timeout=timeout)
    beta.succeed("systemctl reload v6-enrollment")
    switch_epoch = "/run/booted-system/specialisation/withdraw/bin/switch-to-configuration test"
    original_agent = run("systemctl show idr-mesh-agent -p InvocationID --value")
    run(f"printf %s withdrawn > {secret}", switch_epoch)
    alpha.wait_until_succeeds(peers_of_pool + f"length == 0' {target}", timeout=timeout)
    assert run("systemctl show idr-mesh-agent -p InvocationID --value") == original_agent
    beta.fail("systemctl reload v6-enrollment")
    # Only this worker receives the new configuration.
    beta.succeed(f"printf %s withdrawn > {secret}", switch_epoch)
    alpha.wait_until_succeeds(peers_of_pool + f'any(.instanceName == "{live}" and .registrationPresent and .authority[1] == 1)\' {target}', timeout=timeout)
    beta.wait_until_succeeds("systemctl reload v6-enrollment", timeout=timeout)
