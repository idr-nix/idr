import json
import shlex

ctl = "kubectl --kubeconfig=/etc/admin "
pki = "/var/lib/fixture"
label = "idr.io.node-restriction.kubernetes.io/user-namespaces"
nodes = {name: f"{name}.222222222222.mesh" for name in ("east", "west")}
generation = 0
run = machine.succeed


def get(what):
    return json.loads(run(ctl + f"get {what} -o json"))


def apply(*objects):
    body = json.dumps({"apiVersion": "v1", "kind": "List", "items": list(objects)})
    run(f"echo {shlex.quote(body)} | {ctl} apply -f -")


def bootstrap(plan):
    """The real program, with each call as a newer declaration."""
    global generation
    generation += 1
    run(f"echo '{{\"generation\":{generation}}}' > /run/generation",
        f"idr-kubernetes-bootstrap apply /etc/plans/{plan} /etc/bootstrap-config 300 /etc/election")


def await_rollout(plan, level, seconds, revocation=False):
    return f"idr-kubernetes-bootstrap wait /etc/plans/{plan} /etc/bootstrap-config {level} {str(revocation).lower()} {seconds}"


rollout_status = ctl + "get cm -n kube-system idr-pod-isolation-status -o jsonpath='{.data.status}' | "


def status():
    return json.loads(get("cm -n kube-system idr-pod-isolation-status")["data"]["status"])


def phase():
    return get("cm -n kube-system idr-pod-isolation")["data"]["phase"]


def pods(app, namespace="apps"):
    return [p for p in get(f"pod -n {namespace} -l app={app}")["items"] if not p["metadata"].get("deletionTimestamp")]


def ready(pod):
    return any(c["type"] == "Ready" and c["status"] == "True" for c in pod["status"].get("conditions", []))


def process(pod):
    """Container ID and the process's own view of its user namespace."""
    cid = pod["status"]["containerStatuses"][0]["containerID"].split("://")[1]
    pid = run(f"cat $(find /sys/fs/cgroup -type d -name '*{cid}*' | head -1)/cgroup.procs | head -1").strip()
    uids, gids = (run(f"cat /proc/{pid}/{kind}_map").split() for kind in ("uid", "gid"))
    assert uids == gids
    return cid, int(uids[1]), int(uids[2])


def isolated(pod):
    _, start, size = process(pod)
    low = 16777216 if pod["spec"]["nodeName"] == nodes["east"] else 33554432
    return size == 65536 and low <= start < low + 7208960


def template(name, **spec):
    container = {"name": "work", "image": "local.test/probe:v1", "imagePullPolicy": "Never",
                 "resources": {"requests": {"cpu": "50m", "memory": "32Mi"}}}
    return {"metadata": {"labels": {"app": name}},
            "spec": {"automountServiceAccountToken": False, "terminationGracePeriodSeconds": 1, "containers": [container], **spec}}


def workload(kind, name, pod=None, **spec):
    return {"apiVersion": "apps/v1", "kind": kind, "metadata": {"name": name, "namespace": "apps"},
            "spec": {"selector": {"matchLabels": {"app": name}}, "template": template(name, **(pod or {})), **spec}}


def switch(name):
    return f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test"


def rolled(*names):
    for name in names:
        # kubectl has no rollout status for OnDelete.
        wait = "wait --for=jsonpath='{.status.readyReplicas}'=1" if name.startswith("statefulset") else "rollout status"
        run(ctl + f"{wait} -n apps {name} --timeout=240s")


with subtest("Register two workers that share their ID range on an existing cluster"):
    machine.start()
    machine.wait_for_unit("multi-user.target")
    run(f"install -d -m 0711 {pki}", "mkdir -p /run/idr-mesh/leases",
        """echo '{"version":1,"held":true,"until":99999999999}' > /run/idr-mesh/leases/bootstrap.json""",
        "ip address add 10.203.0.9/32 dev lo")
    req = f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
    run(req + "-subj /CN=ca -keyout ca.key -out ca.crt", f"openssl genrsa -out {pki}/sa.key 2048")
    names = "DNS:drain.test,DNS:api.test,IP:10.203.0.1,IP:10.203.0.9"
    for name, subject in {"admin": "admin/O=system:masters", "bootstrap": "bootstrap/O=system:masters", "controller": "blue:drain",
                          "api": "api", "serving": "serving", **{w: f"system:node:{n}/O=system:nodes" for w, n in nodes.items()}}.items():
        usage = f"serverAuth -addext subjectAltName={names}" if name in ("api", "serving") else "clientAuth"
        run(req + f"-CA ca.crt -CAkey ca.key -subj /CN={subject} -addext extendedKeyUsage={usage} -keyout {name}.key -out {name}.crt")
    run(f"chgrp fixture {pki}/*.key && chmod g+r {pki}/*.key", "systemctl start api api2")
    for address in ("10.203.0.1", "10.203.0.9"):
        machine.wait_until_succeeds(ctl + f"--server=https://{address}:443 get --raw=/readyz", timeout=240)
    run("systemctl start manager scheduler")
    run("systemctl start --no-block " + " ".join(f"{worker}-runtime {worker}-cni {worker}-kubelet" for worker in nodes))
    for worker, node in nodes.items():
        machine.wait_until_succeeds(ctl + f"wait --for=condition=Ready node/{node} --timeout=5s", timeout=240)
        uid = get(f"node {node}")["metadata"]["uid"]
        run("openssl genpkey -algorithm Ed25519 -out /run/proof", f"mkdir -m700 /run/{worker}-keys",
            "seed=$(openssl pkey -in /run/proof -outform DER | tail -c 32 | base64 -w0); "
            f"""jq -n --arg s "$seed" '{{version:1,cluster:"blue",nodeName:"{node}",seed:$s}}' > /run/{worker}-keys/owner.json""")
        key = run("openssl pkey -in /run/proof -pubout -outform DER | tail -c 32 | base64 -w0").strip()
        binding = {"version": 1, "nodeName": node, "nodeUID": uid, "cluster": "blue", "publicKey": key}
        run(f"echo {shlex.quote(json.dumps(binding))} > {pki}/{node}")
    # A proof waits for the controller, and for the grants that bootstrap has
    # not installed yet.
    pending = "code=0; idr-kubernetes-drain certify {} 2>&1 || code=$?; test $code = 75"
    assert "Cannot reach the drain controller" in run(pending.format("west"))
    run("systemctl start controller")
    for worker in nodes:
        machine.wait_until_succeeds(pending.format(worker), timeout=120)

with subtest("Workloads run under the old policy"):
    apply({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "apps"}})
    machine.wait_until_succeeds(ctl + "get sa -n apps default", timeout=60)
    bootstrap("before")
    run(ctl + "label node --all example.test/rack=r1")
    cache = workload("DaemonSet", "cache", updateStrategy={"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 1, "maxUnavailable": 0}})
    cache["spec"]["template"]["metadata"]["annotations"] = {"idr.io/daemon-maintenance": "true"}
    cache["spec"]["template"]["spec"]["volumes"] = [{"name": "state", "hostPath": {"path": "/run/cache", "type": "DirectoryOrCreate"}}]
    apply(
        workload("Deployment", "web", replicas=2),
        workload("Deployment", "pinned", {"nodeSelector": {"example.test/rack": "r1"}}, replicas=1),
        # Between its runs, nothing but its template shows that it would fail.
        {"apiVersion": "batch/v1", "kind": "CronJob", "metadata": {"name": "nightly", "namespace": "apps"},
         "spec": {"schedule": "0 0 1 1 *", "jobTemplate": {"spec": {"template": template("nightly", restartPolicy="Never", hostNetwork=True)}}}},
        workload("StatefulSet", "db", replicas=1, serviceName="db", updateStrategy={"type": "OnDelete"}),
        cache,
    )
    rolled("deployment/web", "deployment/pinned", "statefulset/db", "daemonset/cache")
    for name in ("agent", "stubborn"):
        run(ctl + f"rollout status -n infra deployment/{name} --timeout=240s")
    assert all(process(p)[2] == 4294967295 for p in pods("web") + pods("db") + pods("cache"))
    grant = get("grant.example.test apps")
    assert grant["spec"]["namespaceUID"] == get("ns apps")["metadata"]["uid"]

with subtest("Preparation changes no Pod and waits for capable workers"):
    before = {p["metadata"]["uid"] for p in get("pod -n apps")["items"]}
    bootstrap("staged")
    machine.wait_until_succeeds(rollout_status + "jq -e '.verified and .servers == 2'", timeout=120)
    assert phase() == "preparing"
    assert status()["outstanding"] >= 6, status()
    assert {p["metadata"]["uid"] for p in get("pod -n apps")["items"]} == before
    # A deployment does not wait for workers that later deployments bring.
    output = run(await_rollout("staged", "enforced", 30) + " 2>&1")
    assert "enforced once enough workers support it" in output, output
    assert phase() == "preparing" and status()["reason"] == "AwaitingWorkers", status()
    # A worker cannot vouch for itself.
    machine.fail(f"kubectl --server=https://10.203.0.1:443 --certificate-authority={pki}/ca.crt --client-key={pki}/west.key "
                 f"--client-certificate={pki}/west.crt label node {nodes['west']} {label}=v1")

with subtest("The drains that upgrade the workers prove the capability"):
    # Kubelet collects the sandboxes of deleted Pods only once a minute.
    collect = """while sleep 2; do
        for worker in east west; do
            cri="crictl --config=/dev/null --runtime-endpoint=unix:///run/$worker-runtime/containerd.sock"
            $cri pods --state NotReady -q | xargs -r $cri rmp
        done
    done"""
    run("systemd-run --unit=collect --expand-environment=no -E PATH=/run/current-system/sw/bin /run/current-system/sw/bin/sh -c " + shlex.quote(collect))
    run(switch("west"))
    assert phase() == "preparing"
    assert label in get(f"node {nodes['west']}")["metadata"]["labels"]
    assert label not in get(f"node {nodes['east']}")["metadata"]["labels"]
    # Its Pod already runs on a capable worker, but predates enforcement.
    apply(workload("Deployment", "guarded", {"nodeSelector": {"kubernetes.io/hostname": nodes["west"]}}, replicas=1),
          {"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "guarded", "namespace": "apps"},
           "spec": {"minAvailable": 1, "selector": {"matchLabels": {"app": "guarded"}}}},
          {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "task", "namespace": "apps"},
           "spec": {"template": template("task", restartPolicy="Never", nodeSelector={"kubernetes.io/hostname": nodes["west"]})}})
    rolled("deployment/guarded")
    machine.wait_until_succeeds(ctl + "wait -n apps pod -l app=task --for=condition=Ready --timeout=5s", timeout=120)
    # The DaemonSet still runs on a worker that cannot isolate its Pod.
    machine.wait_until_succeeds(rollout_status + "jq -e '.message | contains(\"No eligible worker has room\")'", timeout=120)
    assert phase() == "preparing"
    untouched = {p["metadata"]["uid"]: process(p)[0] for p in pods("guarded") + pods("task")}

with subtest("Immediate enforcement never takes a worker's Pods without room elsewhere"):
    # Cordon first. A replacement under way would keep the turn while its
    # successor has nowhere to go.
    run(ctl + f"cordon {nodes['west']}")
    bootstrap("immediate")
    assert phase() == "enforced"
    # An update cannot finish on a worker that does not isolate yet. Its old
    # Pod stays Ready, so this must not refuse the drain that helps.
    cache["spec"]["template"]["spec"]["containers"][0]["env"] = [{"name": "RELEASE", "value": "two"}]
    apply(cache)
    machine.wait_until_succeeds(ctl + "get pod -n apps -l app=cache -o json | jq -e '[.items[] | select(.spec.nodeName == null and .spec.hostUsers == false)] | length == 1'", timeout=120)
    code, output = machine.execute(switch("both") + " 2>&1")
    assert code and "No eligible worker has room" in output, output
    assert not get("cm -n kube-system idr-worker-drain")["data"].get("operation")
    run(ctl + f"uncordon {nodes['west']}", switch("both"), "systemctl stop collect")
    assert label in get(f"node {nodes['east']}")["metadata"]["labels"]
    run(ctl + "rollout status -n apps daemonset/cache --timeout=240s")
    assert all(isolated(p) for p in pods("cache"))

with subtest("Enforcement reaches both API servers, replacements respect the budget"):
    revision = pods("db")[0]["metadata"]["labels"]["controller-revision-hash"]
    run(await_rollout("immediate", "enforced", 120))
    for address in ("10.203.0.1", "10.203.0.9"):
        reply = machine.fail(ctl + f"--server=https://{address}:443 run refused -n apps --image=x --overrides='{{\"spec\":{{\"hostUsers\":true}}}}' 2>&1")
        assert "IDR Pod isolation requires" in reply, reply
    machine.wait_until_succeeds(ctl + "get pod -n apps -l app=db -o json | jq -e '.items[0] | .spec.hostUsers == false and (.status.conditions | any(.type == \"Ready\" and .status == \"True\"))'", timeout=120)
    machine.wait_until_succeeds(rollout_status + "jq -e 'any(.blocked[]; .reason == \"DisruptionBudget\")'", timeout=120)
    db = pods("db")[0]
    assert isolated(db) and db["metadata"]["labels"]["controller-revision-hash"] == revision
    machine.wait_until_succeeds(ctl + "get sts -n apps db -o json | jq -e '.metadata.annotations[\"idr.io/replacement-lock\"] == null'", timeout=60)
    assert untouched == {p["metadata"]["uid"]: process(p)[0] for p in pods("guarded") + pods("task")}

with subtest("An interrupted replacement resumes and the rollout completes"):
    run(ctl + "patch pdb -n apps guarded --type=merge -p '{\"spec\":{\"minAvailable\":0}}'")
    # The controller lets a refusal stand for a minute, but only in memory.
    run("systemctl restart controller")
    # Interrupt after the eviction was acknowledged, while the replacement
    # is still pending. A request with no answer waits 90 seconds.
    machine.wait_until_succeeds(ctl + """get cm -n kube-system idr-worker-drain -o json |
        jq -e '.data.replacement | fromjson | .sent and (.pod | startswith("guarded-"))' &&
        systemctl kill -s KILL controller""", timeout=120)
    machine.wait_for_unit("controller")
    run(await_rollout("immediate", "migrated", 300))
    moved = [p for app in ("web", "cache", "pinned", "db", "guarded") for p in pods(app)]
    assert len(moved) == 7 and all(ready(p) and isolated(p) for p in moved)
    assert len({process(p)[1] for p in moved}) == 7
    assert sorted(m["reason"] for m in status()["manual"]) == ["CronJobTemplate", "JobStarted"]
    assert process(pods("task")[0])[2] == 4294967295
    run(ctl + "get podreplacements -A --no-headers 2>&1 | grep 'No resources'")

with subtest("A withdrawn exception never strands the corrected component and reports the other"):
    # Evicting its Pod would make this Job run again.
    apply({"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "report", "namespace": "infra"},
           "spec": {"template": template("report", restartPolicy="Never", serviceAccountName="agent")}})
    machine.wait_until_succeeds(ctl + "wait -n infra pod -l app=report --for=condition=Ready --timeout=5s", timeout=40)
    report = pods("report", "infra")[0]
    started = process(report)
    assert started[2] == 4294967295
    bootstrap("withdrawn")
    run(ctl + "rollout status -n infra deployment/agent --timeout=240s")
    # The wait gives a correction three minutes. Its own limit ends it here.
    machine.wait_until_succeeds(rollout_status + "jq -e '.verified and .withdrawn == 0 and any(.failed[]; .reason == \"AdmissionRejected\")'", timeout=240)
    output = machine.fail(await_rollout("withdrawn", "enforced", 6, True) + " 2>&1")
    assert "Admission rejects the successors" in output, output
    assert isolated(pods("agent", "infra")[0]) and not pods("stubborn", "infra")
    assert status()["withdrawn"] == 0 and ("infra", "JobStarted") in [(m["namespace"], m["reason"]) for m in status()["manual"]], status()
    assert [p["metadata"]["uid"] for p in pods("report", "infra")] == [report["metadata"]["uid"]] and process(report) == started
    machine.fail(ctl + "get grant.example.test apps")

with subtest("The previous declaration restores the exception"):
    bootstrap("staged")
    machine.wait_until_succeeds(ctl + "rollout status -n infra deployment/stubborn --timeout=5s", timeout=240)
    run(await_rollout("staged", "migrated", 240, True))

with subtest("Returning to the old policy keeps isolated Pods running"):
    running = {p["metadata"]["uid"]: process(p)[0] for name in ("web", "db", "cache", "pinned", "guarded") for p in pods(name)}
    bootstrap("before")
    run(await_rollout("before", "enforced", 240))
    assert phase() == "off"
    run(ctl + "scale deployment -n apps web --replicas=3")
    rolled("deployment/web")
    assert {p["metadata"]["uid"]: process(p)[0] for name in ("web", "db", "cache", "pinned", "guarded") for p in pods(name) if p["metadata"]["uid"] in running} == running
    newest = [p for p in pods("web") if p["metadata"]["uid"] not in running]
    assert len(newest) == 1 and process(newest[0])[2] == 4294967295

with subtest("With capable workers, a staged rollout enforces on its own"):
    bootstrap("staged")
    run(await_rollout("staged", "migrated", 240))
    assert phase() == "enforced"
    web = pods("web")
    assert len(web) == 3 and all(isolated(p) for p in web)
    assert len([p for p in web if p["metadata"]["uid"] in running]) == 2
