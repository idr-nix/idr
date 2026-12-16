import hashlib
import json
import shlex
from datetime import timedelta

admin = "kubectl --kubeconfig=/etc/admin "
header = "cm workers -n idr-enrollment"
claim = "cm idr-kubernetes-bootstrap -n kube-system"
crd = "crd switches.example.test"
switch = "switches.example.test operator -n idr-addons"
blocked = "journalctl -u initialize -b -o cat | grep unavailable.example.test"
etcd = "etcdctl --endpoints=https://[::1]:2379 --insecure-skip-tls-verify --user=root:public-test-root "
scope = "/idr/mesh/fdb4:cb46:0ef1/services/bbbbbbbbbbbb/"
lease = "/var/lib/idr-mesh/shared/initialize/fdb4-cb46-0ef1-bbbbbbbbbbbb/leases/bootstrap.json"
timeout = timedelta(minutes=4)
run = alpha.succeed


def read(obj: str) -> dict:
    return json.loads(run(admin + "get " + obj + " -o json"))


def progress() -> dict:
    return json.loads(read(claim)["metadata"]["annotations"]["idr.io/progress"])


def measurements() -> dict[str, float]:
    raw = beta.succeed("cat /run/initialize/metrics.prom")
    values = {name.removeprefix("idr_kubernetes_bootstrap_"): float(value)
              for line in raw.splitlines() if not line.startswith("#")
              for name, value in [line.split()]}
    print("Bootstrap work on beta", values)
    return values


with subtest("both candidates boot with no management API"):
    start_all()
    for machine in (alpha, beta):
        machine.wait_for_unit("multi-user.target", timeout=timeout)
        machine.succeed("install -d -m 0711 /var/lib/pki")
    alpha.wait_for_unit("idr-etcd-rbac-main")
    alpha.wait_for_unit("db")
    run("test -f /run/nixos/switch-to-configuration.lock")
    for job in ("initialize-boot", "publish-boot"):
        alpha.wait_until_succeeds(f"test $(systemctl show -P ExecMainStartTimestampMonotonic {job}) -gt 0", timeout=timeout)
    # The registrar's mesh service is also the API endpoint in this fixture.
    run("systemctl stop reg")
    run("systemctl show -p After --value publish-switch | grep -w initialize-apply.service",
        "systemctl show -p After --value publish-switch | grep -w initialize-switch.service")
    req = "cd /var/lib/pki && openssl req -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
    run(req + "-x509 -subj /CN=ca -addext basicConstraints=critical,CA:true -keyout ca.key -out ca.crt")
    # An authority that a later forced replacement removes.
    run(req + "-x509 -subj /CN=leaked -addext basicConstraints=critical,CA:true -keyout leaked.key -out leaked.crt")
    run("cd /var/lib/pki && cat ca.crt leaked.crt > clients.pem && cp clients.pem proxy.pem")
    for name, subject in {
        "admin": "operator/O=system:masters",
        "bootstrap": "bootstrap/O=system:masters",
        "writer": "writer",
        "depot": "depot",
        "registrar": "blue:registrar",
        "drain": "blue:drain",
        "api": "api",
        "drain-server": "drain",
    }.items():
        usage = "serverAuth -addext subjectAltName=DNS:eeeeeeeeeeee.mesh" if name in ("api", "drain-server") else "clientAuth"
        run(
            req + f"-CA ca.crt -CAkey ca.key -subj /CN={subject} -addext extendedKeyUsage={usage} "
            f"-keyout {name}.key -out {name}.crt"
        )
    run(
        "cd /var/lib/pki && openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out jwt.key && "
        "openssl pkey -in jwt.key -pubout -out jwt.pub && chmod 0440 api.* registrar.* writer.* depot.* bootstrap.* drain*"
    )
    for path in ("ca.crt", "bootstrap.crt", "bootstrap.key"):
        data = run("base64 -w0 /var/lib/pki/" + path).strip()
        beta.succeed(f"echo {data} | base64 -d > /var/lib/pki/{path} && chmod 0440 /var/lib/pki/{path}")
    for path in ("clients.pem", "proxy.pem"):
        data = run("base64 -w0 /var/lib/pki/" + path).strip()
        beta.succeed(f"echo {data} | base64 -d > /var/lib/pki/{path}")
    for machine in (alpha, beta):
        machine.succeed("systemd-tmpfiles --create --prefix=/var/lib/pki")
        machine.wait_for_unit("initialize", timeout=timeout)
        machine.succeed("test $(systemctl show -p ActiveState --value initialize-apply) = activating")
    # The first switch must finish even though bootstrap cannot finish
    # until the other machine starts the API.
    beta.succeed("/run/current-system/bin/switch-to-configuration test", timeout=45)
    beta.succeed("systemctl is-active initialize",
                 "test $(systemctl show -p ActiveState --value initialize-apply) = activating",
                 "test $(systemctl show -p ActiveState --value initialize-switch) = activating")
    # The publisher's start fails along with the bootstrap that it requires.
    run("systemctl kill -s KILL initialize")
    alpha.wait_until_succeeds("journalctl -b -u publish -o cat | grep \"failed with result 'dependency'\"", timeout=timeout)
    beta.succeed("test ! -e /var/lib/pki/ca.key && test ! -e /var/lib/pki/jwt.key")
    run("test $(stat -c %a /var/lib/pki/ca.key) = 600")
    run("systemctl restart reg")
    run("systemctl start api")
    alpha.wait_until_succeeds(admin + "get --raw /readyz", timeout=timeout)
    webhook = {
        "apiVersion": "admissionregistration.k8s.io/v1",
        "kind": "ValidatingWebhookConfiguration",
        "metadata": {"name": "unavailable"},
        "webhooks": [{
            "name": "unavailable.example.test",
            "sideEffects": "None",
            "admissionReviewVersions": ["v1"],
            "clientConfig": {"url": "https://127.0.0.1:1"},
            "rules": [{"apiGroups": ["example.test"], "apiVersions": ["v1"], "operations": ["CREATE"], "resources": ["switches"]}],
        }],
    }
    run("echo " + shlex.quote(json.dumps(webhook)) + " | " + admin + "create -f -")
    missing = run(
        """echo '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"absent"}}' | """
        + admin + "get --ignore-not-found -o json -f -"
    )
    assert not missing or json.loads(missing)["items"] == []

with subtest("a competing candidate resumes established infrastructure and retries a late webhook"):
    alpha.wait_until_succeeds(admin + "get " + header, timeout=timeout)
    leader, successor = (alpha, beta) if json.loads(run("cat " + lease))["held"] else (beta, alpha)
    leader.wait_until_succeeds(blocked, timeout=timeout)
    run("kubectl --kubeconfig=/etc/registrar get " + header)
    read("clusterrolebinding idr:idr-node-agents")
    definition = read(crd)
    assert any(c["type"] == "Established" and c["status"] == "True" for c in definition["status"]["conditions"])
    alpha.fail(admin + "get " + switch)
    leader.succeed("jq -e .held " + lease, "systemctl kill -s STOP initialize")
    pending = progress()
    assert not pending["complete"]
    assert run(etcd + "del " + scope + "shared/bootstrap").strip() == "1"
    run(etcd + "del " + scope + "leases/bootstrap")
    leader.succeed("systemctl kill -s KILL initialize")
    original = read(header)
    assert original["immutable"] and json.loads(original["data"]["registry.json"]) == {"version": 2, "cluster": "blue"}
    leader.wait_until_succeeds("systemctl is-failed initialize-apply", timeout=timeout)
    successor.wait_until_succeeds(blocked, timeout=timeout)
    run(admin + "delete validatingwebhookconfiguration unavailable")
    # The controller manager would create the namespace's account.
    successor.wait_until_succeeds(
        """journalctl -b -u initialize -o cat | grep -F 'serviceaccount "default" not found'""", timeout=timeout)
    alpha.fail(admin + "get pod waiting -n idr-addons")
    run(admin + "create sa default -n idr-addons")
    successor.wait_for_unit("initialize-apply", timeout=timeout)
    successor.succeed("""grep '^idr_kubernetes_bootstrap_last_run_phase_seconds{phase="retry_wait"} ' /run/initialize/metrics.prom""")
    done = progress()
    assert done["complete"] and pending["attempt"] != done["attempt"]
    assert done["pins"]["ConfigMap/idr-enrollment/workers"] == original["metadata"]["uid"]
    assert read(header)["metadata"]["uid"] == original["metadata"]["uid"]
    assert read(crd)["metadata"]["uid"] == definition["metadata"]["uid"]
    installed = read(switch)
    assert installed["spec"]["mode"] == "blue"
    lock = "cm idr-worker-drain -n kube-system"
    run(admin + "patch " + lock + """ --type=merge -p '{"data":{"operation":"in-progress"}}'""")
    locked = read(lock)
    # Nobody restarts the killed candidate after an unattended boot.
    leader.wait_until_succeeds("systemctl is-active initialize-apply", timeout=timeout)
    assert read(lock) == locked
    read("role idr-worker-drain -n kube-node-lease")
    daemons = [r for r in read("clusterrole idr-worker-drain")["rules"] if "daemonsets" in r["resources"]]
    assert [r["verbs"] for r in daemons] == [["get", "list"]], daemons
    # The policy already applied to the cluster's first Pod.
    assert read("pod waiting -n idr-addons")["spec"]["hostUsers"] is False
    policy = read("cm idr-pod-isolation -n kube-system")["data"]
    assert policy["phase"] == "enforced" and policy["exempt.idr-addons"] == "operator", policy
    refused = alpha.fail(admin + """create deployment refused -n shop --image=x --dry-run=client -o json | jq '.spec.template.spec.hostUsers=true' | """ + admin + "--as=bootstrap --as-group=system:masters create -f - 2>&1")
    assert "IDR Pod isolation requires" in refused, refused
    granted = read("switches.example.test granted -n idr-addons")
    assert granted["spec"]["report"] == read("ns shop")["metadata"]["uid"]
    run("systemctl start drain")

# Admission in guest namespaces is independent of the publishers recovering.
with subtest("only the virtualization controller's volume attachments share the worker's users"):
    key = "idr.io/isolation-exception"
    evidence = read("cm idr-pod-isolation -n kube-system")["metadata"]["uid"]
    for namespace in ("guests", "others"):
        run(admin + "create ns " + namespace, admin + "create sa default -n " + namespace)

    def create(user, namespace="guests", container="hotplug-disk", annotations=None, **extra):
        restricted = {"runAsNonRoot": True, "runAsUser": 107, "allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}
        owner = {"apiVersion": "v1", "kind": "Pod", "name": "virt-launcher-guest", "uid": "11111111-1111-1111-1111-111111111111", "controller": True}
        pod = {"apiVersion": "v1", "kind": "Pod",
               "metadata": {"generateName": "hp-volume-", "namespace": namespace, "ownerReferences": [owner],
                            "labels": {"kubevirt.io": "hotplug-disk"}, "annotations": annotations or {}},
               "spec": {"containers": [{"name": container, "image": "example.test/launcher", "securityContext": restricted,
                                     "command": ["/bin/sh", "-c", "/usr/bin/container-disk --copy-path /path/hp"]}],
                        "volumes": [{"name": "disk", "persistentVolumeClaim": {"claimName": "disk"}}], **extra}}
        return "echo " + shlex.quote(json.dumps(pod)) + f" | {admin} --as={user} --as-group=system:masters create -o json -f -"

    attachment = json.loads(run(create("virt-controller")))
    assert "hostUsers" not in attachment["spec"] and attachment["metadata"]["annotations"][key] == evidence
    for copy in (create("someone"), create("virt-controller", "others"), create("virt-controller", container="app"),
                 create("virt-controller", volumes=[{"name": "host", "hostPath": {"path": "/"}}])):
        other = json.loads(run(copy))
        assert other["spec"]["hostUsers"] is False and key not in other["metadata"].get("annotations", {}), other
    for forged in (create("someone", annotations={key: evidence}), create("virt-controller", "others", annotations={key: evidence})):
        assert "Only admission records" in alpha.fail(forged + " 2>&1")

    target = f"pod -n guests {attachment['metadata']['name']} "
    ordinary = f"pod -n guests {other['metadata']['name']} "
    ready = {"status": {"conditions": [{"type": "Ready", "status": "True"}]}}
    run(admin + f"patch {target} --subresource=status --type=merge -p '{json.dumps(ready)}'", admin + f"label {target} seen=true")
    image = {"spec": {"containers": [{"name": "hotplug-disk", "image": "example.test/other"}]}}
    inspection = {"spec": {"ephemeralContainers": [{"name": "debug", "image": "example.test/debug"}]}}
    for change in (f"patch {target} -p '{json.dumps(image)}'", f"patch {target} --subresource=ephemeralcontainers -p '{json.dumps(inspection)}'"):
        assert "cannot change" in alpha.fail(admin + change + " 2>&1")
    mark = {"metadata": {"annotations": {key: evidence}}}
    for change in (f"annotate {target} {key}-", f"annotate {ordinary} {key}={evidence}", f"patch {ordinary} --subresource=status --type=merge -p '{json.dumps(mark)}'"):
        assert "Only admission records" in alpha.fail(admin + change + " 2>&1")
    run(admin + f"patch {ordinary} --subresource=ephemeralcontainers -p '{json.dumps(inspection)}'")
    binding = {"apiVersion": "v1", "kind": "Binding", "metadata": {"name": other["metadata"]["name"], **mark["metadata"]}, "target": {"kind": "Node", "name": "none"}}
    path = f"/api/v1/namespaces/guests/pods/{other['metadata']['name']}/binding"
    assert "Only admission records" in alpha.fail("echo " + shlex.quote(json.dumps(binding)) + f" | {admin} create --raw {path} -f - 2>&1")

    def reported(query):
        alpha.wait_until_succeeds(admin + f"get cm idr-pod-isolation-status -n kube-system -o jsonpath='{{.data.status}}' | jq -e '{query}'", timeout=timeout)

    def permit(requester):
        patch = {"data": {"hotplug.guests": requester, "revision": "fixture" if requester is None else declared["revision"]}}
        run(admin + "patch cm idr-pod-isolation -n kube-system --type=merge -p " + shlex.quote(json.dumps(patch)))

    declared = read("cm idr-pod-isolation -n kube-system")["data"]
    # A running guest uses the volume, so its withdrawal needs a person. The
    # controller assesses evictions only outside the worker turn above.
    run(admin + "patch " + lock + """ --type=merge -p '{"data":{"operation":null}}'""")
    permit(None)
    reported('.withdrawn == 1 and any(.manual[]; .reason == "VirtualMachine")')
    run(admin + "patch " + lock + """ --type=merge -p '{"data":{"operation":"in-progress"}}'""")
    locked = read(lock)
    permit(declared["hotplug.guests"])
    reported(".exempt == 1 and .withdrawn == 0 and .outstanding == 0")
    assert read("pod -n guests " + attachment["metadata"]["name"])["metadata"]["uid"] == attachment["metadata"]["uid"]

with subtest("two publishers keep to the namespaces of their declarations"):
    alpha.wait_until_succeeds("systemctl is-active publish", timeout=timeout)
    assert read("cm orders -n shop")["data"]["color"] == "green"
    for namespace in ["idr-addons", "shop"]:
        pod = read("cronjob permissions -n " + namespace)["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        volume = pod["volumes"][0]["secret"]
        assert volume["defaultMode"] == 0o400 and volume["items"][0]["mode"] == 0o500
    run("kubectl --kubeconfig=/etc/registrar get " + header)
    alpha.fail("kubectl --kubeconfig=/etc/writer get " + header)
    alpha.fail("kubectl --kubeconfig=/etc/writer get clusterroles")
    for action in ["create crds", "patch clusterroles", "create rolebindings -n shop", "patch switches.example.test -n idr-addons"]:
        alpha.fail("kubectl --kubeconfig=/etc/writer auth can-i " + action)
    read("clusterrole idr:kubelet-serving-approver")
    read("clusterrole idr:test-agent")
    alpha.wait_until_succeeds("systemctl is-active publish-depot", timeout=timeout)
    assert read("cm stock -n depot-east")["data"]["bolts"] == "12"
    for user, own, other in (("writer", "shop", "depot-east"), ("depot", "depot-east", "shop")):
        run(f"kubectl --kubeconfig=/etc/{user} get secrets -n {own}")
        alpha.fail(f"kubectl --kubeconfig=/etc/{user} get secrets -n {other}")
        # Nor would more rights than these let it write there.
        refused = alpha.fail(f"{admin} --as={user} --as-group=system:masters create cm intruder -n {other} 2>&1")
        assert "Only declared writers can change this namespace" in refused, refused

with subtest("aggregated APIs stop trusting an authority that the API servers no longer declare"):
    keys = ("client-ca-file", "requestheader-client-ca-file")

    def trusted(key: str) -> str:
        return run(
            admin + f"""get cm extension-apiserver-authentication -n kube-system -o json | jq -r '.data["{key}"]' > /run/trusted.pem && """
            "openssl crl2pkcs7 -nocrl -certfile /run/trusted.pem | openssl pkcs7 -print_certs -noout"
        )

    for key in keys:
        assert "CN=leaked" in trusted(key)
    # A forced replacement, deployed to the API server and both candidates. The timers
    # would remove the authority before the check has seen it.
    timer = "initialize-authentication.timer"
    for machine in (alpha, beta):
        machine.succeed(f"systemctl is-active {timer} && systemctl stop {timer} initialize-authentication",
                        "cd /var/lib/pki && cp ca.crt clients.pem && cp ca.crt proxy.pem")
    run("systemctl restart api")
    alpha.wait_until_succeeds(admin + "get --raw /readyz", timeout=timeout)
    # The API server keeps every authority that has not expired.
    for key in keys:
        assert "CN=leaked" in trusted(key)
    # As the timer does every five minutes.
    run("systemctl start initialize-authentication")
    for key in keys:
        listed = trusted(key)
        assert "CN=leaked" not in listed and "CN=ca" in listed, listed
    run("grep -Fx 'idr_kubernetes_bootstrap_undeclared_authorities{key=\"client-ca-file\"} 0' /run/initialize-authentication/metrics.prom")
    for machine in (alpha, beta):
        machine.succeed(f"systemctl start {timer}")

with subtest("the drain controller can change workloads only within its admission policies"):
    phase = read("cm idr-pod-isolation -n kube-system")["data"]["phase"]
    assert phase == "enforced", phase
    actor = admin + "--as=blue:drain -n shop "
    for daemonset in ("worker -n idr-addons", "any -n shop"):
        run(admin + f"auth can-i patch daemonset/{daemonset} --as=blue:drain")
    alpha.fail(admin + "auth can-i patch daemonset/other -n idr-addons --as=blue:drain")
    spec: dict[str, object] = {"containers": [{"name": "db", "image": "example.test/db"}]}
    template = {"metadata": {"labels": {"app": "db"}}, "spec": spec}
    database = {"apiVersion": "apps/v1", "kind": "StatefulSet", "metadata": {"name": "db", "namespace": "shop"},
                "spec": {"replicas": 0, "serviceName": "db", "selector": {"matchLabels": {"app": "db"}}, "template": template}}
    run("echo " + shlex.quote(json.dumps(database)) + " | " + admin + "--as=bootstrap --as-group=system:masters create -f -")
    refused = alpha.fail(actor + """patch statefulset db --type=merge -p '{"spec":{"replicas":1}}' 2>&1""")
    assert "can only change the replacement lock" in refused, refused
    run(actor + "annotate statefulset db idr.io/replacement-lock=test", actor + "annotate statefulset db idr.io/replacement-lock-")
    spec["hostNetwork"] = True
    refused = alpha.fail("echo " + shlex.quote(json.dumps(database)) + " | " + admin + "--as=bootstrap --as-group=system:masters apply -f - 2>&1")
    assert "IDR Pod isolation requires spec.template.spec.hostNetwork" in refused, refused
    run("systemctl start drain")

with subtest("a switch and its rollback withdraw and restore grants and a component, and preserve data, operator fields and lock"):
    base = beta.succeed("readlink -f /run/current-system").strip()
    change = base + "/specialisation/changed/bin/switch-to-configuration test"
    agent = "clusterrole idr:test-agent"
    before = read(agent)
    binding = "clusterrolebinding idr:idr-node-agents"
    old_binding = read(binding)
    cilium = "clusterrolebinding cilium"
    preissued = read(cilium)
    can_read = admin + "auth can-i get services --as=preissued-agent"
    run(can_read)
    component = {part: read(part + " -n idr-addons") for part in
                 ("serviceaccount component", "configmap component", "service component", "deployment component", "pod waiting")}
    # A claim, and Pods' ephemeral volumes, hold data.
    keeps = {part: read(part + " -n idr-addons") for part in ("pvc component", "daemonset scratch")}
    run(admin + "patch " + switch + """ --field-manager=operator --type=merge -p '{"spec":{"report":"healthy"}}'""")
    run(admin + "delete " + binding)
    assert run(etcd + "del " + scope + "shared/bootstrap").strip() == "1"
    beta.succeed(f"echo {installed['metadata']['uid']} > /run/switch-uid", change)
    # The switch above also waited for the running controller's proof.
    beta.succeed("systemctl show initialize-isolation -p ExecMainStatus -p ExecMainExitTimestampMonotonic | grep -E '=[1-9]' | grep -v Status")
    assert json.loads(read("cm idr-pod-isolation-status -n kube-system")["data"]["status"])["verified"]
    beta.succeed("journalctl -b -u initialize -o cat | grep 'Concurrent update during ownership transfer of Switch/idr-addons/operator'")
    for noise in ("Unexpected read through kubectl", "managedFields"):
        beta.fail(f"journalctl -b -u initialize -o cat | grep '{noise}'")
    assert read(switch)["status"]["observed"]
    assert progress()["complete"] and progress()["target"] != done["target"]
    # The switch also waited until the API enforces the narrower policy.
    policy = read("cm idr-pod-isolation -n kube-system")["data"]
    assert "exempt.idr-addons" not in policy and policy["revoked.idr-addons"] == "operator", policy
    rollout = json.loads(read("cm idr-pod-isolation-status -n kube-system")["data"]["status"])
    assert rollout["verified"] and rollout["revision"] == policy["revision"] and rollout["servers"] == 1, rollout
    alpha.fail(admin + "get switches.example.test granted -n idr-addons")
    assert read(switch)["spec"] == {"mode": "green", "report": "healthy"}
    assert read(agent)["rules"][0]["verbs"] == ["get", "list"]
    assert not read(cilium).get("subjects")
    assert read(cilium)["metadata"]["uid"] == preissued["metadata"]["uid"]
    alpha.fail(can_read)
    replacement = read(binding)
    assert replacement["metadata"]["uid"] != old_binding["metadata"]["uid"]
    assert replacement["roleRef"] == old_binding["roleRef"]
    assert replacement["metadata"]["uid"] == progress()["pins"]["ClusterRoleBinding//idr:idr-node-agents"]
    run("kubectl --kubeconfig=/etc/registrar get " + header)
    run("kubectl --kubeconfig=/etc/writer auth can-i patch configmap/orders -n shop")
    # The change dropped the depot's declaration and a controller of the shop.
    monitor = "idr-state-blue.shop." + hashlib.sha256(b"blue:monitor").hexdigest()[:16]
    revocable = ["role " + monitor + " -n shop", "rolebinding " + monitor + " -n shop",
                 "role idr-state-depot.depot-east -n depot-east", "rolebinding idr-state-depot.depot-east -n depot-east",
                 "clusterrole idr-state-depot.depot-east", "validatingadmissionpolicy idr-state-depot.depot-east",
                 "validatingadmissionpolicybinding idr-state-depot.depot-east"]
    for withdrawn in revocable + [part + " -n idr-addons" for part in component]:
        alpha.fail(admin + "get " + withdrawn)
    for part, kept in keeps.items():
        assert read(part + " -n idr-addons")["metadata"]["uid"] == kept["metadata"]["uid"]
    beta.succeed("journalctl -b -u initialize -o cat | grep -Fx 'Keeping DaemonSet/idr-addons/scratch, which has Pods with ephemeral volumes'")
    assert read("cm stock -n depot-east")["data"]["bolts"] == "12"
    assert read("ns shop")["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "baseline"
    # A repair that stopped after creation but before recording the new UID
    # leaves the previous UID in the claim and the same mark on the new role.
    beta.wait_until_succeeds("systemctl show -p ActiveState --value initialize | grep -x inactive", timeout=timeout)
    added = read("clusterrole idr:test-added")
    saved_uid = added["metadata"]["uid"]
    run(admin + "delete clusterrole idr:test-added")
    added["metadata"] = {k: added["metadata"][k] for k in ("annotations", "name")}
    run("echo " + shlex.quote(json.dumps(added)) + " | " + admin + "create -f -")
    assert saved_uid in progress()["pins"].values()
    assert read("clusterrole idr:test-added")["metadata"]["uid"] != saved_uid
    # A move from an inventory to grants can stop with the new mark and
    # the old inventory entry. The role has the same UID.
    moved = "clusterrole idr:test-moved"
    token = read(claim)["metadata"]["uid"]
    run(admin + f"annotate {moved} idr.io/infrastructure- idr.io/bootstrap={token}")
    assert read(moved)["metadata"]["uid"] in progress()["pins"].values()
    beta.succeed(base + "/bin/switch-to-configuration test")
    assert progress()["target"] == done["target"]
    # The look for damage that follows keeps the installation's figures.
    beta.wait_until_succeeds("test /run/initialize/metrics.prom -nt /run/initialize/install.prom && systemctl show -p ActiveState --value initialize | grep -x inactive", timeout=timeout)
    beta.succeed("grep -x 'idr_kubernetes_bootstrap_run_outcome{outcome=\"unchanged\"} 1' /run/initialize/metrics.prom",
                 "grep '^idr_kubernetes_bootstrap_run_seconds{outcome=\"installed\"} ' /run/initialize/install.prom")
    for restored in revocable:
        read(restored)
    for part, withdrawn in component.items():
        assert read(part + " -n idr-addons")["metadata"]["uid"] != withdrawn["metadata"]["uid"]
    for part, kept in keeps.items():
        assert read(part + " -n idr-addons")["metadata"]["uid"] == kept["metadata"]["uid"]
    assert read("ns shop")["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "restricted"
    alpha.fail(admin + "get clusterrole idr:test-added")
    alpha.fail(admin + "get " + moved)
    policy = read("cm idr-pod-isolation -n kube-system")["data"]
    assert policy["exempt.idr-addons"] == "operator" and "revoked.idr-addons" not in policy, policy
    assert read("switches.example.test granted -n idr-addons")["metadata"]["uid"] != granted["metadata"]["uid"]
    assert read(switch)["metadata"]["uid"] == installed["metadata"]["uid"]
    assert read(switch)["status"]["observed"]
    assert read(switch)["spec"] == {"mode": "blue", "report": "healthy"}
    assert read(agent)["rules"] == before["rules"]
    assert read(cilium)["subjects"] == preissued["subjects"]
    assert read(cilium)["metadata"]["uid"] == preissued["metadata"]["uid"]
    run(can_read)
    assert read(agent)["metadata"]["uid"] == before["metadata"]["uid"]
    run("kubectl --kubeconfig=/etc/registrar get " + header)
    run("kubectl --kubeconfig=/etc/writer auth can-i patch configmap/orders -n shop")
    assert read(lock) == locked
    assert read(header) == original
    assert read("cm orders -n shop")["data"]["color"] == "green"

with subtest("a binding recreated under the same name needs approval by UID"):
    copied = read(cilium)["metadata"]["annotations"]
    run(admin + "delete " + cilium, admin + "create clusterrolebinding cilium --clusterrole=view --user=somebody")
    run(admin + "patch " + cilium + " --type=merge -p " + shlex.quote(json.dumps({"metadata": {"annotations": copied}})))
    foreign = read(cilium)
    assert foreign["metadata"]["uid"] != preissued["metadata"]["uid"]
    beta.fail("systemctl restart initialize-apply")
    beta.succeed("journalctl -b -u initialize -o cat | grep approvedReplacements | grep " + foreign["metadata"]["uid"])
    assert read(cilium) == foreign
    run(admin + "delete " + cilium)
    beta.succeed("systemctl restart initialize-apply")

with subtest("a deployment repairs fields and restores deleted objects"):
    before = progress()
    run(admin + "patch " + agent + """ --type=json -p '[{"op":"replace","path":"/rules","value":[]}]'""")
    run(admin + "delete " + crd, admin + "delete " + cilium, admin + "delete " + binding)
    run(admin + "--as=bootstrap --as-group=system:masters label ns shop pod-security.kubernetes.io/enforce=privileged --overwrite")
    beta.succeed("systemctl restart initialize-apply",
                 "grep -x 'idr_kubernetes_bootstrap_run_outcome{outcome=\"repaired\"} 1' /run/initialize/metrics.prom",
                 "grep '^idr_kubernetes_bootstrap_run_seconds{outcome=\"repaired\"} ' /run/initialize/install.prom")
    assert read("ns shop")["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "restricted"
    assert read(agent)["rules"] == [{"apiGroups": [""], "resources": ["services"], "verbs": ["get"]}]
    assert read(switch)["spec"] == {"mode": "blue"}
    read("switches.example.test granted -n idr-addons")
    assert [read(cilium)[k] for k in ("roleRef", "subjects")] == [preissued[k] for k in ("roleRef", "subjects")]
    assert read(binding)["roleRef"] == old_binding["roleRef"]
    repaired = progress()
    assert repaired["complete"] and repaired["attempt"] != before["attempt"]
    assert repaired["pins"]["ClusterRoleBinding//idr:idr-node-agents"] == read(binding)["metadata"]["uid"]
    # An unchanged deployment looks for damage too, and writes nothing without any.
    run(admin + "delete " + agent)
    beta.succeed(base + "/bin/switch-to-configuration test")
    alpha.wait_until_succeeds(admin + "get " + agent, timeout=timeout)
    beta.wait_until_succeeds("systemctl show -p ActiveState --value initialize | grep -x inactive", timeout=timeout)
    repair = measurements()
    assert repair['run_outcome{outcome="repaired"}'] == 1
    assert repair['last_run_objects{action="written"}'] > 0 and repair['last_run_objects{action="removed"}'] == 0
    assert repair["last_run_kubectl_calls"] > 0 and repair["last_run_cpu_seconds"] > 0
    pins = progress()["pins"]
    assert pins.keys() == repaired["pins"].keys()
    assert [uid for key, uid in pins.items() if repaired["pins"][key] != uid] == [read(agent)["metadata"]["uid"]]
    unchanged = read(claim)
    beta.succeed("systemctl restart initialize-apply")
    assert read(claim) == unchanged
    verified = measurements()
    assert verified["runs_total"] == repair["runs_total"] + 1

with subtest("a worker turn defers the wait, and a correction has time to arrive"):
    held = "/run/idr-kubernetes-drain/hold-publishers"
    ran = "systemctl show initialize-isolation -p ExecMainStartTimestampMonotonic --value"
    last = beta.succeed(ran)
    beta.succeed(f"install -D /dev/null {held}", base + "/bin/switch-to-configuration test")
    assert beta.succeed(ran) == last
    run("systemctl stop drain")
    published = read("cm idr-pod-isolation-status -n kube-system")["data"]["status"]

    def report(failed):
        patch = {"data": {"status": json.dumps(dict(json.loads(published), failed=failed))}}
        run(admin + "patch cm idr-pod-isolation-status -n kube-system --type=merge -p " + shlex.quote(json.dumps(patch)))

    report([{"namespace": "shop", "pod": "db-0", "owner": "StatefulSet/db", "reason": "AdmissionRejected", "message": "Not corrected yet"}])
    beta.succeed(f"rm {held}", "systemctl start --no-block initialize-isolation")
    beta.wait_until_succeeds("journalctl -b -u initialize-isolation -o cat | grep 'Not corrected yet'", timeout=timeout)
    beta.succeed("systemctl show initialize-isolation -p ActiveState --value | grep -x activating")
    report([])
    beta.wait_until_succeeds("systemctl show initialize-isolation -p ActiveState -p Result | sort | xargs | grep -x 'ActiveState=inactive Result=success'", timeout=timeout)
    beta.wait_until_succeeds("systemctl show -p ActiveState --value initialize | grep -x inactive", timeout=timeout)
    clean = measurements()
    assert clean["runs_total"] == verified["runs_total"] + 1
    assert clean['run_outcome{outcome="unchanged"}'] == 1 and clean["last_run_gets"] > 0
    assert clean['last_run_phase_seconds{phase="checks"}'] > 0
    assert clean["last_run_kubectl_calls"] == clean['last_run_objects{action="written"}'] == clean['last_run_objects{action="removed"}'] == 0
    assert read(claim) == unchanged
    run("systemctl start drain")

with subtest("a returning candidate, and one whose run was lost after a deployment, finish once the API is back"):
    run("systemctl stop api")
    # A deployment leaves this file.
    run("install -D /dev/null /run/nixos/switch-to-configuration.lock", "systemctl restart --no-block initialize-apply")
    alpha.wait_until_succeeds("systemctl is-active initialize", timeout=timeout)
    run("systemctl kill -s KILL initialize")
    alpha.wait_until_succeeds("systemctl is-failed initialize-apply", timeout=timeout)
    # The restart stopped the publisher, and its start failed with the run.
    alpha.fail("systemctl is-active publish")
    beta.shutdown()
    beta.start()
    beta.wait_for_unit("multi-user.target", timeout=timeout)
    beta.wait_for_unit("initialize", timeout=timeout)
    beta.succeed("test $(systemctl show -p ActiveState --value initialize-apply) = activating")
    run("systemctl start api")
    beta.wait_for_unit("initialize-apply", timeout=timeout)
    alpha.wait_until_succeeds("systemctl is-active initialize-apply", timeout=timeout)
    assert read(header) == original
    assert read(lock) == locked

with subtest("Pod creation can continue while bootstrap restores lost isolation settings"):
    preview = admin + "run recovery -n idr-addons --image=example.test/recovery --restart=Never --dry-run=server -o json"
    run(preview + " | jq -e '.spec.hostUsers == false'")
    for record in (claim, "cm idr-pod-isolation -n kube-system"):
        assert "The cluster depends on this object" in alpha.fail(admin + "delete " + record + " --dry-run=server 2>&1")
    run(admin + "delete validatingadmissionpolicybinding idr-bootstrap-records")
    alpha.wait_until_succeeds(admin + "delete cm idr-pod-isolation -n kube-system", timeout=timeout)
    alpha.wait_until_succeeds(preview + " | jq -e '.spec.hostUsers != false'", timeout=timeout)
    beta.succeed("systemctl restart initialize-apply")
    assert read("cm idr-pod-isolation -n kube-system")["metadata"]["uid"] != evidence
    retry(lambda _: "The cluster depends on this object" in alpha.execute(admin + "delete " + claim + " --dry-run=server 2>&1")[1], timeout=timeout)

with subtest("a live deployment fails on registry loss without reinitializing"):
    assert "Restore it with etcd" in alpha.fail(admin + "delete " + header + " 2>&1")
    # As a loss of the database would.
    run(admin + "delete validatingadmissionpolicybinding idr-worker-registry-idr-enrollment")
    alpha.wait_until_succeeds(admin + "delete " + header, timeout=timeout)
    beta.fail(change)
    beta.succeed("systemctl is-failed initialize-apply", "grep -x 'idr_kubernetes_bootstrap_run_failed 1' /run/initialize/metrics.prom")
    # Nothing repeats a refusal.
    beta.wait_until_succeeds("journalctl -b -u initialize-recover -o cat | grep 'Bootstrap was refused'", timeout=timeout)
    alpha.fail(admin + "get " + header)
    beta.fail("systemctl restart initialize-apply")
    alpha.fail(admin + "get " + header)
    for key in ("uid", "resourceVersion", "creationTimestamp", "managedFields"):
        original["metadata"].pop(key, None)
    run("echo " + shlex.quote(json.dumps(original)) + " | " + admin + "create -f -")
    beta.fail("systemctl restart initialize-apply")
    run(admin + "delete validatingadmissionpolicybinding idr-bootstrap-records")
    alpha.wait_until_succeeds(admin + "delete " + claim, timeout=timeout)
    beta.fail("systemctl restart initialize-apply")
    alpha.fail(admin + "get " + claim)
    assert read(lock) == locked

with subtest("the publisher that alpha's lost run took down returns by itself"):
    alpha.wait_until_succeeds("systemctl is-active publish", timeout=timeout)
