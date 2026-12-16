# The scenario of the binding controller. The fixture before it provides
# `cluster`, `deployments`, and `controller` to start, stop and await.
voice = "calls.voice"
# The rights and policies of the last declaration.
authority: set[str] = set()


def deploy(name: str) -> dict:
    """Bootstrap applies a declaration, without waiting for the controller."""
    d = deployments[name]
    cluster.apply(*(o for wave in d["infrastructure"] for o in wave["resources"]))
    cluster.apply(*(o for objects in d["inventories"] for o in objects))
    wanted = {o["metadata"]["name"] for o in d["inventories"][1]}
    for b in cluster.get(f"{IDR}podmeshbindings")["items"]:
        declared = "idr.io/pod-mesh-declaration" in b["metadata"].get("annotations", {})
        if declared and b["metadata"]["name"] not in wanted:
            cluster.ok("bootstrap", "DELETE", f"{IDR}podmeshbindings/{b['metadata']['name']}")
    # Bootstrap withdraws rights and policies without waiting for finalizers.
    current = {cluster.address(o) for wave in d["infrastructure"] for o in wave["resources"] if o["kind"].startswith(("ClusterRole", "Role", "Validating", "Mutating"))}
    for path in authority - current:
        cluster.ok("bootstrap", "DELETE", path)
    authority.clear()
    authority.update(current)
    return d


def workload(replicas: int, version: str = "1") -> dict:
    return {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {"name": "voice", "namespace": "calls"},
        "spec": {
            "replicas": replicas,
            "selector": {"matchLabels": {"app": "voice"}},
            "template": {
                "metadata": {"labels": {"app": "voice"}, "annotations": {"version": version}},
                "spec": {"serviceAccountName": "voice", "terminationGracePeriodSeconds": 30, "containers": [{"name": "voice", "image": "voice"}, {"name": "helper", "image": "helper"}]},
            },
        },
    }


def pod(account: str = "voice", namespace: str = "calls", **spec) -> dict:
    containers = spec.pop("containers", [{"name": "voice", "image": "voice"}])
    meta = {"name": "trial", "namespace": namespace, **spec.pop("metadata", {})}
    return {"apiVersion": "v1", "kind": "Pod", "metadata": meta, "spec": {"serviceAccountName": account, "containers": containers, **spec}}


def status(pods: list[dict], credential: str) -> list[tuple[str, str]]:
    out = []
    for p in pods:
        for c in p.get("status", {}).get("conditions", []):
            if c["type"] == "idr.io/pod-mesh-state":
                held = json.loads(c["message"])["credentials"][credential]
                out.append((held["projected"], held["result"]))
    return out


def receive(credential: str, generation: str) -> None:
    for node in cluster.available.values():
        node[credential] = generation


def rotation(credential: str = "account") -> dict:
    return cluster.binding(voice)["status"].get("rotations", {}).get(credential, {})


def ready(count: int = 3) -> bool:
    pods = cluster.live()
    return len(pods) == count and all(any(c["type"] == "Ready" and c["status"] == "True" for c in p.get("status", {}).get("conditions", [])) for p in pods)


dry = cluster.path("pods") + "?dryRun=All"

with subtest("a declared binding holds Pods back until it is approved"):
    d = deploy("earlier")
    for node in cluster.available:
        capacity = {"pods": "2", "cpu": "8", "memory": "8Gi"}
        cluster.ok("admin", "POST", "/api/v1/nodes", {"apiVersion": "v1", "kind": "Node", "metadata": {"name": node}, "status": {"capacity": capacity, "allocatable": capacity}})
        # Admission taints a Node until its kubelet reports.
        cluster.ok("admin", "PATCH", f"/api/v1/nodes/{node}", {"spec": {"taints": None}}, MERGE)
    workloads = cluster.path("deployments", base="/apis/apps/v1")
    # An API server applies a new policy after a moment.
    for _ in range(20):
        if cluster.api("other", "POST", workloads + "?dryRun=All", workload(3))[0] >= 400:
            break
        time.sleep(0.5)
    cluster.refused("publisher", "POST", dry, pod(), "is not approved yet")
    cluster.refused("other", "POST", workloads, workload(3), "Only the binding's writers")
    cluster.ok("publisher", "POST", workloads, workload(3))
    controller.start(d)
    cluster.until("approval", lambda: cluster.condition(voice, "Approved")[0] == "True")

with subtest("Pods wait for a worker that implements the template"):
    cluster.until("marked Pods", lambda: len(cluster.live()) == 3, 90)
    assert not any("nodeName" in p["spec"] for p in cluster.live())
    # Workers and the cluster get the next template before any Pod started.
    d = deploy("base")
    worker = "idr.io.node-restriction.kubernetes.io/pod-mesh-voice"
    cluster.until("Pods for the next workers", lambda: [p["spec"]["nodeSelector"][worker] for p in cluster.live()] == [d["generations"]["voice"]] * 3)
    for node in cluster.available:
        cluster.refused(node, "PATCH", f"/api/v1/nodes/{node}", {"metadata": {"labels": {worker: d["generations"]["voice"]}}}, "is not allowed to modify labels", MERGE)
        cluster.ok("admin", "PATCH", f"/api/v1/nodes/{node}", {"metadata": {"labels": {worker: d["generations"]["voice"]}}}, MERGE)
    cluster.until("a settled binding", lambda: ready() and cluster.settled(voice, d["id"]))
    for p in cluster.live():
        spec = p["spec"]
        assert p["metadata"]["annotations"]["idr.io/pod-mesh"].startswith(voice + "/")
        assert {m["mountPath"] for m in spec["containers"][0]["volumeMounts"]} >= {"/run/idr-mesh", "/run/account", "/run/key"}
        assert "/run/account" not in {m["mountPath"] for m in spec["containers"][1].get("volumeMounts", [])}
        assert spec["dnsConfig"]["nameservers"] == ["127.0.0.53"] and spec["readinessGates"] == [{"conditionType": "idr.io/pod-mesh"}]

with subtest("admission refuses what would leave the binding's limits"):
    real = cluster.live()[0]["metadata"]
    mark = {"idr.io/pod-mesh": real["annotations"]["idr.io/pod-mesh"]}
    label = {"idr.io/pod-mesh": real["labels"]["idr.io/pod-mesh"]}
    driver = [{"name": "v", "csi": {"driver": "mesh.idr.io"}}]
    cluster.ok("other", "POST", dry, pod("default"))
    for body, message in [
        (pod("default", metadata={"annotations": mark}), "Only a mesh binding"),
        (pod("default", metadata={"annotations": mark, "labels": label}), "does not belong to an approved mesh binding"),
        (pod("default", volumes=driver), "Only a mesh binding"),
        (pod(), "Only the binding's writers"),
    ]:
        cluster.refused("other", "POST", dry, body, message)
    raw = [{"name": "voice", "image": "voice", "securityContext": {"capabilities": {"add": ["NET_RAW"]}}}]
    for body, message in [
        (pod(hostNetwork=True), "network, process or IPC namespace"),
        (pod(containers=raw), "drop NET_RAW"),
        (pod(volumes=[{"name": "h", "hostPath": {"path": "/"}}]), "cannot mount paths"),
        (pod(nodeName="east"), "scheduler must place"),
        (pod(dnsPolicy="None", dnsConfig={"nameservers": ["192.0.2.1"]}), "Custom name servers"),
        (pod(containers=[{"name": "helper", "image": "helper", "volumeMounts": [{"name": "idr-mesh-account", "mountPath": "/x", "readOnly": True}]}]), "Only the containers"),
    ]:
        cluster.refused("publisher", "POST", dry, body, message)
    # containerd ignores the prefix and the case that these containers rely on.
    def unclear(**c: list[str]) -> dict:
        return pod(containers=[{"name": "voice", "image": "voice", "securityContext": {"capabilities": c}}])

    assert "NET_RAW" in cluster.ok("publisher", "POST", dry, unclear(drop=["CAP_NET_RAW"]))["spec"]["containers"][0]["securityContext"]["capabilities"]["drop"]
    cluster.refused("publisher", "POST", dry, unclear(add=["net_admin"]), "privileged or administer")
    # Worker maintenance previews a successor without being a writer.
    preview = cluster.ok("drain", "POST", dry, pod())
    assert preview["spec"]["containers"][0]["securityContext"]["capabilities"]["drop"] == ["NET_RAW"]
    def debugger(c: dict) -> dict:
        return {"spec": {"ephemeralContainers": [{"name": "debug", "image": "debug", **c}]}}

    path = cluster.path("pods", real["name"]) + "/ephemeralcontainers"
    assert cluster.ok("other", "PATCH", path + "?dryRun=All", debugger({}), STRATEGIC)["spec"]["ephemeralContainers"][0]["securityContext"]["capabilities"]["drop"] == ["NET_RAW"]
    cluster.refused("other", "PATCH", path, debugger({"securityContext": {"capabilities": {"add": ["NET_ADMIN"]}}}), "privileged or administer", STRATEGIC)
    cluster.refused("other", "PATCH", path, debugger({"volumeMounts": [{"name": "idr-mesh-account", "mountPath": "/x", "readOnly": True}]}), "Only the containers", STRATEGIC)
    cluster.refused("publisher", "PATCH", cluster.path("pods", real["name"]), {"metadata": {"annotations": {"idr.io/pod-mesh": None}}}, "keeps the mark", MERGE)

with subtest("the controller cannot cancel another controller's replacement"):
    requests = cluster.path("podreplacements", base="/apis/idr.io/v1")
    foreign = {
        "apiVersion": "idr.io/v1", "kind": "PodReplacement", "metadata": {"name": "other"},
        "spec": {"requester": "other", "mode": "Replace", "pod": {"name": "absent", "uid": "absent"}},
    }
    cluster.refused("mesh", "POST", requests, foreign, "only its own replacement requests")
    cluster.ok("admin", "POST", requests, foreign)
    cluster.refused("mesh", "DELETE", requests + "/other", None, "only its own replacement requests")
    cluster.ok("admin", "DELETE", requests + "/other")

with subtest("administrators of a namespace bind only where a template lets them"):
    lab = cluster.get("/api/v1/namespaces/lab")["metadata"]["uid"]
    def own(template: str, **spec: Any) -> dict[str, Any]:
        return {"apiVersion": "idr.io/v1", "kind": "PodMeshBinding", "metadata": {"name": "lab.tool"}, "spec": {"namespace": "lab", "namespaceUID": lab, "serviceAccountName": "tool", "template": template, **spec}}

    bindings = f"{IDR}podmeshbindings"
    cluster.refused("other", "POST", bindings, own("open"), "needs the verb bind")
    cluster.refused("lab", "POST", bindings, own("open", rawNetworkContainers=["tool"]), "Only the cluster declaration can allow NET_RAW")
    cluster.refused("lab", "PATCH", f"{bindings}/{voice}", {"spec": {"containers": ["helper"]}}, "through the cluster declaration", MERGE)
    # Never approved, in a namespace that the declaration does not name.
    stray = own("voice", namespace="stray", namespaceUID=cluster.get("/api/v1/namespaces/stray")["metadata"]["uid"])
    stray["metadata"]["name"] = "stray.tool"
    cluster.ok("lab", "POST", bindings, stray)
    cluster.until("denial", lambda: cluster.condition("stray.tool", "Approved")[:2] == ("False", "NotPermitted"))
    cluster.ok("lab", "DELETE", f"{bindings}/stray.tool")
    assert cluster.api("admin", "GET", f"{bindings}/stray.tool")[0] == 404
    cluster.ok("lab", "POST", bindings, own("voice"))
    cluster.until("denial", lambda: cluster.condition("lab.tool", "Approved")[:2] == ("False", "NotPermitted"))
    cluster.ok("lab", "PATCH", f"{bindings}/lab.tool", {"spec": {"template": "open"}}, MERGE)
    cluster.until("approval", lambda: cluster.condition("lab.tool", "Approved")[0] == "True")
    cluster.ok("lab", "DELETE", f"{bindings}/lab.tool")
    cluster.until("withdrawal", lambda: cluster.api("admin", "GET", f"{bindings}/lab.tool")[0] == 404)

with subtest("a rotation outlasts the deployment and reloads one Pod at a time"):
    first = {p["metadata"]["uid"] for p in cluster.live()}
    d = deploy("account2")
    # The workers deploy later. Reaching the deadline leaves the rotation live.
    cluster.until("the new credential", lambda: rotation().get("generation") == "account-2")
    active = controller.leader()
    active.succeed("/run/booted-system/specialisation/account2/bin/switch-to-configuration test", timeout=patience)
    active.succeed("journalctl --sync && journalctl -u pod-mesh-deployment -o cat | grep 'Timed out waiting for mesh bindings'")
    assert rotation()["phase"] == "Rolling" and not cluster.settled(voice, d["id"])
    receive("account", "account-2")
    cluster.turns.clear()
    cluster.until("the rotation", lambda: cluster.settled(voice, d["id"]) and status(cluster.live(), "account") == [("account-2", "Verified")] * 3)
    assert len(cluster.turns) == 3 and {p["metadata"]["uid"] for p in cluster.live()} == first, cluster.turns

with subtest("an independent Secret reload reaches whichever worker sees it first"):
    cluster.available["east"]["token"] = "uid.8"
    cluster.until("the first worker's reload", lambda: rotation("token").get("generation") == "uid.8" and ("uid.8", "Verified") in status(cluster.live(), "token"))
    assert rotation("token")["phase"] == "Independent" and cluster.condition(voice, "Settled")[1] == "Reloading"
    cluster.available["west"]["token"] = "uid.8"
    cluster.until("the other worker's reload", lambda: cluster.settled(voice, d["id"]) and status(cluster.live(), "token") == [("uid.8", "Verified")] * 3)

with subtest("the first failure stops the rotation, also after its Pod is gone"):
    cluster.turns.clear()
    names = sorted(p["metadata"]["name"] for p in cluster.live())
    cluster.refusing = {names[0]}
    d = deploy("account3")
    receive("account", "account-3")
    cluster.until("the pause", lambda: rotation().get("phase") == "Paused")
    assert rotation()["failure"]["podName"] == names[0] and len(cluster.turns) == 1
    assert cluster.condition(voice, "Settled")[:2] == ("False", "RotationPaused")
    controller.restart()
    cluster.ok("publisher", "DELETE", cluster.path("pods", names[0]))
    cluster.until("a replacement", lambda: ready() and names[0] not in {p["metadata"]["name"] for p in cluster.live()})
    for _ in range(5):
        cluster.kubelet()
        time.sleep(1)
    assert rotation()["phase"] == "Paused" and len(cluster.turns) == 1, cluster.turns

with subtest("deploying the same declaration again resumes it"):
    cluster.refusing = set()
    controller.deployment(d, lambda: cluster.until("the rotation", lambda: cluster.settled(voice, d["id"])))
    assert {g for g, _ in status(cluster.live(), "account")} == {"account-3"}

with subtest("a credential that needs new processes replaces Pods within their disruption budget"):
    cluster.ok("admin", "POST", cluster.path("poddisruptionbudgets", base="/apis/policy/v1"), {"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "voice"}, "spec": {"maxUnavailable": 0, "selector": {"matchLabels": {"app": "voice"}}}})
    before = {p["metadata"]["uid"] for p in cluster.live()}
    d = deploy("key2")
    receive("key", "key-2")
    cluster.until("the block", lambda: cluster.condition(voice, "Settled")[1] == "ReplacementBlocked")
    assert {p["metadata"]["uid"] for p in cluster.live()} == before
    cluster.ok("admin", "PATCH", cluster.path("poddisruptionbudgets", "voice", "/apis/policy/v1"), {"spec": {"maxUnavailable": 1}}, MERGE)
    cluster.until("the replacement", lambda: cluster.settled(voice, d["id"]) and ready(), 120)
    assert not before & {p["metadata"]["uid"] for p in cluster.live()}
    assert not cluster.get(cluster.path("podreplacements", base="/apis/idr.io/v1"))["items"]

with subtest("a new trust bundle replaces Pods by default"):
    before = {p["metadata"]["uid"] for p in cluster.live()}
    assert status(cluster.live(), "trust") == [("ca-1", "Current")] * 3
    receive("trust", "ca-2")
    cluster.until("the new trust bundle", lambda: ready() and not before & {p["metadata"]["uid"] for p in cluster.live()} and cluster.settled(voice, d["id"]), 120)
    assert status(cluster.live(), "trust") == [("ca-2", "Current")] * 3

with subtest("a changed template replaces Pods, and only the active controller waits for it"):
    job = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "import"}, "spec": {"template": {"spec": {"serviceAccountName": "voice", "restartPolicy": "Never", "containers": [{"name": "import", "image": "import"}]}}}}
    jobs = cluster.path("jobs", base="/apis/batch/v1")
    cluster.ok("publisher", "POST", jobs, job)
    task = cluster.until("the Job's Pod", lambda: next((p["metadata"]["uid"] for p in cluster.live() if p["metadata"]["name"].startswith("import-") and p.get("status", {}).get("phase") == "Running"), None))
    before = {p["metadata"]["uid"] for p in cluster.live()}
    d = deploy("slower")
    controller.deployment(d, lambda: cluster.until("the replacement", lambda: cluster.settled(voice, d["id"]) and ready(4), 120))
    assert before & {p["metadata"]["uid"] for p in cluster.live()} == {task}
    assert "Pods of Jobs" in cluster.condition(voice, "Settled")[2]
    cluster.ok("publisher", "DELETE", jobs + "/import?propagationPolicy=Background")
    cluster.until("the Job's end", ready)
    assert all(c["lifecycle"]["preStop"]["sleep"]["seconds"] == 5 for p in cluster.live() for c in p["spec"]["containers"])
    # The declaration lets one container send raw packets if it asks.
    def asks(name: str) -> list[dict]:
        return [{"name": name, "image": name, "securityContext": {"capabilities": {"add": ["NET_RAW"]}}}]

    cluster.ok("publisher", "POST", dry, pod(containers=asks("voice")))
    cluster.refused("publisher", "POST", dry, pod(containers=asks("helper")), "drop NET_RAW")

with subtest("a new application version resolves a failed rotation, another replica of the old one does not"):
    cluster.turns.clear()
    names = sorted(p["metadata"]["name"] for p in cluster.live())
    cluster.silent = {names[0]}
    deploy("account4")
    receive("account", "account-4")
    # The worker never answers. Its turn ends a minute after the reload should have.
    cluster.until("the pause", lambda: rotation().get("phase") == "Paused", 170)
    assert "did not report" in rotation()["failure"]["message"] and len(cluster.turns) == 0
    cluster.silent = set()
    cluster.ok("publisher", "PATCH", cluster.path("deployments", "voice", "/apis/apps/v1"), {"spec": {"template": {"metadata": {"annotations": {"version": "2"}}}}}, MERGE)
    cluster.until("the new version", lambda: ready() and not {p["metadata"]["name"] for p in cluster.live()} & set(names) and cluster.condition(voice, "Settled")[0] == "True", 90)

with subtest("a change that workers implement replaces running Pods within their disruption budget"):
    def uids() -> set[str]:
        return {p["metadata"]["uid"] for p in cluster.live()}

    before = uids()
    old = cluster.live()[0]["spec"]["nodeSelector"][worker]
    d = deploy("relaxed")
    new = d["generations"]["voice"]
    assert new != old
    # Maintenance previews the successor of a standalone Pod from the Pod.
    standalone = pod(nodeSelector={worker: old})
    cluster.until("a preview of the new version", lambda: cluster.api("drain", "POST", dry, standalone)[1].get("spec", {}).get("nodeSelector", {}).get(worker) == new)
    cluster.refused("publisher", "POST", dry, standalone, "Leave the node label")
    # No worker implements it yet: one successor waits, the other Pods stay.
    cluster.until("the first successor", lambda: len(before & uids()) == 2 and len(uids()) == 3)
    assert [p["spec"]["nodeSelector"][worker] for p in cluster.live() if p["metadata"]["uid"] not in before] == [new]
    for node in cluster.available:
        cluster.ok("admin", "PATCH", f"/api/v1/nodes/{node}", {"metadata": {"labels": {worker: new}}}, MERGE)
    cluster.until("the replacements", lambda: ready() and cluster.settled(voice, d["id"]) and not before & uids(), 120)
    # A kubelet that starts again keeps them all.
    assert {p["spec"]["nodeSelector"][worker] for p in cluster.live()} == {new}

with subtest("a Pod with a changed address, or that its worker took off the mesh, is replaced alone"):
    for change in ("moved", "revoked"):
        before = uids()
        changed = min(before)
        cluster.pods[changed][change] = True
        cluster.until("the replacement", lambda: ready() and changed not in uids() and cluster.settled(voice, d["id"]))
        assert before - uids() == {changed}

with subtest("a service moves to another namespace once its Pods have left the mesh"):
    before = {p["metadata"]["uid"] for p in cluster.live()}
    d = deploy("moved")
    controller.deployment(d, lambda: cluster.until("the withdrawal", lambda: cluster.api("admin", "GET", f"{bindings}/{voice}")[0] == 404 and ready() and cluster.settled("lab.voice", d["id"]), 120))
    for p in cluster.live():
        assert p["metadata"]["uid"] not in before and "idr.io/pod-mesh" not in p["metadata"].get("annotations", {})
        assert not any("csi" in v for v in p["spec"].get("volumes", []))
    assert list(cluster.get(f"{IDR}podmeshregistries/approved")["bindings"]) == ["lab.voice"]

with subtest("only a deployment retries what failed, not a restart of the controller"):
    runs = "journalctl --sync && journalctl -u pod-mesh-deployment -o cat | grep -c ^Starting"
    active = controller.leader()
    active.wait_until_succeeds("awk '$1 == \"idr_pod_mesh_controller_cpu_seconds_total\" && $2 > 0 {seen=1} END {exit !seen}' /run/pod-mesh/metrics.prom", timeout=patience)
    before_restart = active.succeed(runs)
    active.succeed("systemctl restart pod-mesh")
    assert active.succeed(runs) == before_restart
