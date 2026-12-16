# The real API server enforces admission, resource versions and eviction.
# Supply the status reports that KubeVirt and the CSI controller would write.
source, destination = workers[0][2], workers[2][2]
kv = "kubevirt.io/v1"
ready = {"type": "Ready", "status": "True"}
lock_key = "idr.io/migration-lock"
busybox = east.succeed("cat /etc/guest-shell").strip()


def read(resource):
    return json.loads(east.succeed(ctl + "get " + resource + " -o json"))


def patch(resource, body, status=False):
    flags = " --subresource=status" if status else ""
    east.succeed(ctl + "patch " + resource + flags + " --type=merge -p " + shlex.quote(json.dumps(body)))


def report(resource, fields):
    patch(resource, {"status": fields}, True)


def owner(api, kind, name, uid):
    return {"apiVersion": api, "kind": kind, "name": name, "uid": uid, "controller": True}


def now():
    return east.succeed("date -u +%Y-%m-%dT%H:%M:%SZ").strip()


def launcher(name, node, migration=None, guest="guest", instance=None, selector=None, script=None):
    instance = instance or vmi_uid
    labels = {"kubevirt.io": "virt-launcher", "kubevirt.io/created-by": instance}
    if migration:
        labels["kubevirt.io/migrationJobUID"] = migration
    launch = json.loads(json.dumps(spec))
    launch.update(volumes=[], nodeName=node, restartPolicy="Never")
    if selector:
        launch["nodeSelector"] = selector
    if not migration:
        launch["containers"][0]["command"] = [busybox, "sh", "-c", script or f"until test -f /done; do {busybox} sleep 1; done"]
    if script:
        # A loaded machine gets the time to let it end by itself.
        launch["terminationGracePeriodSeconds"] = 30
    apply({"apiVersion": "v1", "kind": "Pod",
           "metadata": {"name": name, "annotations": {"kubevirt.io/domain": guest},
                        "labels": labels, "ownerReferences": [owner(kv, "VirtualMachineInstance", guest, instance)]},
           "spec": launch})
    east.succeed(ctl + f"wait --for=condition=Ready pod/{name} --timeout=65s")
    return read("pod/" + name)["metadata"]["uid"]


with subtest("Install the admission bundle and simulate KubeVirt control-plane records"):
    for kind in ("VirtualMachine", "VirtualMachineInstance", "VirtualMachineInstanceMigration"):
        plural = kind.lower() + "s"
        schema = {"type": "object", "x-kubernetes-preserve-unknown-fields": True}
        apply({"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
               "metadata": {"name": plural + ".kubevirt.io"},
               "spec": {"group": "kubevirt.io", "scope": "Namespaced",
                        "names": {"kind": kind, "plural": plural, "singular": kind.lower()},
                        "versions": [{"name": "v1", "served": True, "storage": True, "subresources": {"status": {}},
                                      "schema": {"openAPIV3Schema": {"type": "object",
                                                                    "properties": {"spec": schema, "status": schema}}}}]}})
        east.succeed(ctl + f"wait --for=condition=Established crd/{plural}.kubevirt.io --timeout=45s")
    for n in (source, destination):
        patch("node/" + n, {"metadata": {"labels": {"kubevirt.io/schedulable": "true"},
                                         "annotations": {"kubevirt.io/heartbeat": now()}}, "spec": {"taints": None}})
    vm = "virtualmachines/guest"
    vmi = "virtualmachineinstances/guest"
    migrations = "virtualmachineinstancemigrations"
    apply({"apiVersion": kv, "kind": "VirtualMachine", "metadata": {"name": "guest"},
           "spec": {"template": {"spec": {}}}})
    vm_uid = read(vm)["metadata"]["uid"]
    apply({"apiVersion": kv, "kind": "VirtualMachineInstance", "metadata": {"name": "guest",
           "ownerReferences": [owner(kv, "VirtualMachine", "guest", vm_uid)]}, "spec": {"evictionStrategy": "LiveMigrate"}})
    vmi_uid = read(vmi)["metadata"]["uid"]
    src_uid = launcher("source", source)
    conditions = [ready, {"type": "LiveMigratable", "status": "True"}]
    report(vmi, {"conditions": conditions, "phase": "Running", "nodeName": source, "activePods": {src_uid: source}})


def refuse(message):
    code, out = east.execute(switch("sync") + " 2>&1")
    assert code and message in out, out
    assert not turn() and not read(migrations)["items"]
    assert read("pod/source")["metadata"]["uid"] == src_uid


def provider_rpc(action, expected, checked=None, joint=False):
    stamp = east.succeed("date -u +%Y-%m-%dT%H:%M:%S.%6NZ").strip()
    patch("lease/" + source + " -n kube-node-lease", {"spec": {"renewTime": stamp}})
    path = "/var/lib/idr-kubernetes-drain/pool."
    machine, names = (west, ["pool", "sibling"]) if joint else (east, ["pool"])
    put(machine, path + "request", {"version": 1, "state": [action, names, {"ticket": ticket, "action": action, "checkedProviders": checked, "claims": {}}]})
    machine.succeed("systemctl start pool-drain-rpc")
    key, reply = json.loads(machine.succeed("cat " + path + "reply"))["state"]
    if reply["tag"] == "Collect":
        history, reply = reply["contents"]
        assert history == [[source, "default", "source", src_uid]]
        assert not east.succeed(cri + "pods -q").strip()
    assert key == action and reply["tag"] in expected.split(), reply
    return reply.get("contents")


with subtest("Cluster defaults, nonmigratable guests and missing admission cannot authorize a move"):
    refuse("intent")
    patch(vm, {"spec": {"template": {"spec": {"evictionStrategy": "LiveMigrate"}}}})
    report(vmi, {"conditions": [ready, {"type": "LiveMigratable", "status": "False"}]})
    refuse("migratable")
    report(vmi, {"conditions": conditions})
    # Bootstrap can still be installing the policy, so the worker asks again.
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "fence", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    assert "admission fence" in provider_rpc("Begin", "Waiting")
    assert not turn() and not read(migrations)["items"]
    east.succeed(ctl + "create -f /etc/migration.json")
    probe = ctl + f"annotate --dry-run=server {vm} {lock_key}=bad"
    east.wait_until_succeeds(f"({probe} 2>&1 || true) | grep 'Only the drain controller'", timeout=30)


with subtest("Cancel pinning before submission and reject a delayed Step"):
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "pin", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Waiting")
    assert "Pinning" in turn()
    provider_rpc("Cancel", "Waiting")
    provider_rpc("Step", "Fault")
    provider_rpc("Cancel", "Done")
    assert not turn() and not read(migrations)["items"]
    for resource in (vm, vmi):
        assert lock_key not in read(resource)["metadata"].get("annotations", {})


with subtest("Recover a definitive migration denial without replay or guest eviction"):
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "deny", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Waiting")
    role = "role/idr-worker-migrations"
    rules = read(role)["rules"]
    patch(role, {"rules": [dict(r, verbs=[v for v in r["verbs"] if v != "create"]) for r in rules]})
    can_create = ctl + "auth can-i --as=blue:drain create virtualmachineinstancemigrations.kubevirt.io"
    east.wait_until_succeeds('test "$(' + can_create + ' || true)" = no', timeout=25)
    assert "HTTP 403" in provider_rpc("Step", "Fault")
    assert "Denied" in turn() and not read(migrations)["items"]
    east.succeed("systemctl restart controller")
    report(vmi, {"conditions": [dict(ready, status="False"), conditions[1]]})
    provider_rpc("Cancel", "Fault")
    assert lock_key in read(vm)["metadata"]["annotations"]
    report(vmi, {"conditions": conditions})
    provider_rpc("Cancel", "Waiting")
    provider_rpc("Cancel", "Done")
    assert not turn() and read("pod/source")["metadata"]["uid"] == src_uid
    assert lock_key not in read(vmi)["metadata"].get("annotations", {})
    patch(role, {"rules": rules})
    east.wait_until_succeeds(can_create, timeout=25)


with subtest("Recover a recorded failure only on the original healthy source"):
    patch("node/" + destination, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    # The guest has migrated before.
    report(vmi, {"migrationState": {"migrationUid": "earlier", "completed": True}})
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "abort", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Waiting")
    provider_rpc("Step", "Waiting")
    failed = read(migrations)["items"][0]
    east.succeed("systemctl restart controller")
    provider_rpc("Cancel", "Waiting")
    assert len(read(migrations)["items"]) == 1 and turn()
    # KubeVirt can delete a locked instance only once it has ended.
    removal = ctl + f"delete --dry-run=server {vmi}"
    east.fail(removal)
    report(vmi, {"phase": "Failed"})
    east.succeed(removal)
    report(vmi, {"phase": "Running"})
    report(migrations + "/" + failed["metadata"]["name"], {"phase": "Failed"})
    provider_rpc("Step", "Fault")
    provider_rpc("Cancel", "Waiting")
    provider_rpc("Cancel", "Done")
    assert not turn() and read("pod/source")["metadata"]["uid"] == src_uid
    east.succeed(ctl + "delete " + migrations + "/" + failed["metadata"]["name"])
    # A cancel also ends the turn once the migration or the guest is gone.
    for outcome in ("deleted", "ended"):
        ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": outcome, "revision": ""}
        ticket["revision"] = provider_rpc("Probe", "Offer")
        provider_rpc("Begin", "Held")
        provider_rpc("Step", "Waiting")
        provider_rpc("Step", "Waiting")
        job = migrations + "/" + read(migrations)["items"][0]["metadata"]["name"]
        if outcome == "deleted":
            east.succeed(ctl + "delete " + job)
            assert "was deleted" in provider_rpc("Step", "Fault")
        else:
            report(vmi, {"phase": "Failed"})
            report(job, {"phase": "Failed"})
        provider_rpc("Cancel", "Waiting")
        provider_rpc("Cancel", "Done")
        assert not turn() and read("pod/source")["metadata"]["uid"] == src_uid
        for resource in (vm, vmi):
            assert lock_key not in read(resource)["metadata"].get("annotations", {})
    report(vmi, {"phase": "Running", "migrationState": None})
    east.succeed(ctl + "delete " + job)

with subtest("One guarded migration, independent VM updates and no launcher eviction"):
    patch("node/" + destination, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    east.succeed("systemd-run --unit=move " + switch("sync"))
    east.wait_until_succeeds(ctl + f"get {migrations} -o json | jq -e '.items | length == 1'", timeout=50)
    job = read(migrations)["items"][0]
    job_id, job_name = job["metadata"]["uid"], job["metadata"]["name"]
    assert job["spec"] == {"vmiName": "guest", "addedNodeSelector": {"kubernetes.io/hostname": destination}}
    for resource in (vm, vmi):
        assert read(resource)["metadata"]["annotations"][lock_key] == job_name
        east.fail(ctl + f"delete {resource} --wait=false",
                  ctl + f"""patch {resource} --type=merge -p '{{"spec":{{"evictionStrategy":"None"}}}}'""",
                  ctl + f"annotate {resource} {lock_key}-")
    apply({"apiVersion": kv, "kind": "VirtualMachine", "metadata": {"name": "unrelated"}, "spec": {"running": True}})
    patch("virtualmachines/unrelated", {"spec": {"running": False}})
    report(vm, {"ready": True})
    assert read("pod/source")["metadata"]["uid"] == src_uid
    target_uid = launcher("target", destination, job_id)
    handoff = {"migrationUid": "different", "sourceNode": source, "targetNode": destination, "sourcePod": "source",
               "targetPod": "target", "completed": True}
    report(migrations + "/" + job_name, {"phase": "Succeeded", "migrationState": dict(handoff, migrationUid=job_id)})
    report(vmi, {"migrationState": handoff, "nodeName": destination, "activePods": {target_uid: destination}})
    east.wait_until_succeeds("journalctl -u move | grep 'unambiguous live handoff'", timeout=35)
    report(vmi, {"migrationState": dict(handoff, migrationUid=job_id)})
    east.wait_until_succeeds("journalctl -u move | grep 'Source launcher or attachment still exists'", timeout=35)
    assert job_id in turn()
    # The workload exits successfully while the old Pod and activePods entry remain.
    container_id = read("pod/source")["status"]["containerStatuses"][0]["containerID"].split("://")[1]
    sandbox_id = east.succeed(cri + "pods -q").strip()
    assert sandbox_id
    east.succeed(cri + f"exec {container_id} {busybox} touch /done")
    east.wait_until_succeeds(ctl + "get pod/source -o jsonpath='{.status.phase}' | grep -x Succeeded", timeout=50)
    patch("node/" + destination, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    east.wait_until_succeeds("systemctl show move -p ActiveState --value | grep -x inactive", timeout=195)
    assert not turn() and read(vmi)["metadata"]["uid"] == vmi_uid and read(vm)["metadata"]["uid"] == vm_uid
    assert read("pod/target")["metadata"]["uid"] == target_uid
    assert read("pod/source")["metadata"]["uid"] == src_uid
    assert not east.succeed(cri + "pods -q").strip()
    east.succeed(f"journalctl -u move | grep 'Collected stopped launcher sandbox {sandbox_id}'")
    for resource in (vm, vmi):
        assert lock_key not in read(resource)["metadata"].get("annotations", {})
    assert not read("node/" + source)["spec"].get("unschedulable")

with subtest("A joint turn reserves the guest's next destination outside both workers"):
    for machine, unit, _ in workers:
        machine.wait_until_succeeds(f"idr-kubernetes-drain certify {unit}", timeout=45)
    patch("node/" + source, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}, "spec": {"taints": None}})
    sibling = workers[1][2]
    ticket = {"bindings": [json.loads(west.succeed(f"cat {pki}/{n}")) for n in (destination, sibling)],
              "operation": "joint", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer", joint=True)
    provider_rpc("Begin", "Held", joint=True)
    assert read("node/" + destination)["spec"]["unschedulable"] and read("node/" + sibling)["spec"]["unschedulable"]
    assert vmi_uid in turn() and read("node/" + source)["metadata"]["uid"] in turn()
    provider_rpc("Cancel", "Waiting", joint=True)
    provider_rpc("Cancel", "Done", joint=True)
    assert not turn() and read("pod/target")["metadata"]["uid"] == target_uid

with subtest("A guest that cannot migrate leaves with its launcher only if its VM starts it again"):
    patch("node/" + destination, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    # With a DaemonSet's Pod on the worker, the drain waits for the guest's next launcher.
    opted = {"idr.io/daemon-maintenance": "true", "idr.io/disposable-empty-dir": "true"}
    helper_spec = json.loads(json.dumps(spec))
    helper_spec["volumes"].append({"name": "state", "hostPath": {"path": "/run/helper", "type": "DirectoryOrCreate"}})
    helper_spec["containers"][0]["command"] = [busybox, "sh", "-c", f"until test -f /done; do {busybox} sleep 1; done"]
    apply({"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "helper"},
           "spec": {"selector": {"matchLabels": {"app": "helper"}},
                    "template": {"metadata": {"labels": {"app": "helper"}, "annotations": opted}, "spec": helper_spec}}})
    helper = read("ds/helper")
    report("ds/helper", {"observedGeneration": helper["metadata"]["generation"], "currentNumberScheduled": 1, "desiredNumberScheduled": 1,
                         "updatedNumberScheduled": 1, "numberReady": 1, "numberAvailable": 1, "numberMisscheduled": 0})
    apply({"apiVersion": "v1", "kind": "Pod", "spec": dict(helper_spec, nodeName=source),
           "metadata": {"name": "helper-pool", "labels": {"app": "helper"}, "annotations": opted,
                        "ownerReferences": [owner("apps/v1", "DaemonSet", "helper", helper["metadata"]["uid"])]}})
    east.succeed(ctl + "wait --for=condition=Ready pod/helper-pool --timeout=65s")
    strategy = {"evictionStrategy": "LiveMigrateIfPossible"}

    def guest(name, pod, run, selector=None, script=None):
        template = dict(strategy, nodeSelector=selector) if selector else strategy
        apply({"apiVersion": kv, "kind": "VirtualMachine", "metadata": {"name": name},
               "spec": {"runStrategy": run, "template": {"spec": template}}})
        owner_ref = owner(kv, "VirtualMachine", name, read("virtualmachines/" + name)["metadata"]["uid"])
        apply({"apiVersion": kv, "kind": "VirtualMachineInstance", "metadata": {"name": name, "ownerReferences": [owner_ref]}, "spec": template})
        instance = read("virtualmachineinstances/" + name)["metadata"]["uid"]
        uid = launcher(pod, source, guest=name, instance=instance, selector=selector, script=script)
        report("virtualmachineinstances/" + name, {"conditions": [ready, {"type": "LiveMigratable", "status": "False"}],
                                                   "phase": "Running", "nodeName": source, "activePods": {uid: source}})

    def restarts(placement, n):
        sample = f'idr_kubernetes_drain_guest_restarts_total{{namespace="default",placement="{placement}"}} {n}.0'
        east.wait_until_succeeds(f"grep -Fx '{sample}' /run/controller/metrics.prom", timeout=60)

    # Its launcher shuts down cleanly, and its removal takes long.
    clean = f"trap 'exit 0' TERM; while :; do {busybox} sleep 1 & wait; done"
    held = {"metadata": {"finalizers": ["idr.test/hold"]}}
    guest("restart", "restarting", "RerunOnFailure", script=clean)
    patch("pod/restarting", held)
    jobs = len(read(migrations)["items"])
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "restart", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    assert "runStrategy Always" in provider_rpc("Begin", "Refused")
    patch("virtualmachines/restart", {"spec": {"runStrategy": "Always"}})
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Held")
    east.succeed(ctl + "wait --for=jsonpath='{.status.phase}'=Succeeded pod/restarting --timeout=60s")
    assert read("pod/restarting")["metadata"]["deletionTimestamp"]
    report("virtualmachineinstances/restart", {"phase": "Succeeded", "conditions": []})
    assert "termination" in provider_rpc("Step", "Waiting")
    patch("pod/restarting", {"metadata": {"finalizers": None}})
    east.wait_until_succeeds("! " + ctl + "get pod/restarting", timeout=60)
    # Another worker could run its next launcher, but none starts. A cancel
    # reopens the worker, where its VirtualMachine would start it.
    assert "replacement" in provider_rpc("Step", "Waiting")
    assert "settled" in provider_rpc("Cancel", "Waiting")
    provider_rpc("Cancel", "Done")
    assert not turn() and len(read(migrations)["items"]) == jobs
    assert not read("node/" + source)["spec"].get("unschedulable")
    east.succeed(ctl + "delete virtualmachines/restart virtualmachineinstances/restart")
    # A guest that no other worker can host leaves without a successor, and
    # its VirtualMachine starts it again once the worker reopens.
    guest("pinned", "pinned", "Always", {"kubernetes.io/hostname": source})
    # The turn waits for the launcher of a guest that was stopped before.
    launcher("stopping", source, guest="stopped", instance="stopped", script=clean)
    patch("pod/stopping", held)
    east.succeed(ctl + "delete pod/stopping --wait=false")
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "stay", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    assert "default/stopping to terminate" in provider_rpc("Begin", "Waiting")
    assert not turn()
    patch("pod/stopping", {"metadata": {"finalizers": None}})
    east.wait_until_succeeds("! " + ctl + "get pod/stopping", timeout=60)
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Held")
    east.wait_until_succeeds("! " + ctl + "get pod/pinned", timeout=60)
    provider_rpc("Step", "Held")
    assert "Available" in turn()
    provider_rpc("Cancel", "Done")
    assert not turn() and len(read(migrations)["items"]) == jobs
    assert not read("node/" + source)["spec"].get("unschedulable")
    # A guest that is deleted before its lock does not hold the turn.
    guest("gone", "gone", "Always")
    report("virtualmachineinstances/gone", {"conditions": conditions})
    patch("node/" + destination, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "gone", "revision": ""}
    ticket["revision"] = provider_rpc("Probe", "Offer")
    provider_rpc("Begin", "Held")
    provider_rpc("Step", "Waiting")
    assert "Pinning" in turn()
    east.succeed(ctl + "delete virtualmachines/gone virtualmachineinstances/gone")
    provider_rpc("Step", "Fault")
    provider_rpc("Cancel", "Waiting")
    provider_rpc("Cancel", "Done")
    assert not turn()
    east.succeed(ctl + "delete virtualmachines/pinned virtualmachineinstances/pinned pod/gone pod/helper-pool ds/helper")
    # Later subtests expect no sandbox in the worker's runtime.
    east.wait_until_succeeds(collect + f"sandboxes=$({cri}pods -q) && test -z \"$sandboxes\"", timeout=90)
    # Checked last, since the controller writes its metrics only every 30 seconds.
    restarts("other-worker", 1)
    restarts("same-worker", 1)


# Exercise provider lifecycle with API reports only. Do not mount devices or
# run a second privileged driver. The last subtest adds containers, listeners
# and the runtime of a worker for the half of the protocol on the host.
def provider_pod(name, profile, suffix, unauthorized=False):
    daemon = read("ds/" + name)
    pod = daemon["spec"]["template"]
    pod_name = name + suffix
    pod["metadata"].update(name=pod_name, ownerReferences=[owner("apps/v1", "DaemonSet", name, daemon["metadata"]["uid"])])
    pod["metadata"]["labels"]["pod-template-generation"] = daemon["metadata"]["annotations"]["deprecated.daemonset.template.generation"]
    pod["spec"]["nodeName"] = source
    if unauthorized:
        pod["spec"]["volumes"][0]["hostPath"]["path"] = "/tmp"
    apply(dict(pod, apiVersion="v1", kind="Pod"))
    status = {"name": name, "image": "local.test/missing:v1", "imageID": "fixture", "ready": True,
              "restartCount": 0, "containerID": "containerd://" + pod_name, "state": {"running": {}}}
    report("pod/" + pod_name, {"conditions": [ready], "phase": "Running", "containerStatuses": [status]})


def provider_template(name, profile):
    account = profile["serviceAccount"]
    east.succeed(ctl + "create serviceaccount " + account)
    pod_labels = {"kubevirt.io": name}
    approved = {"idr.io/daemon-maintenance": "true", "idr.io/disposable-empty-dir": "true"}
    volumes = [{"name": n, "hostPath": {"path": p}} for n, p in profile["hostPaths"].items()]
    volumes.append({"name": "scratch", "emptyDir": {}})
    container = {"name": name, "image": "local.test/missing:v1", "imagePullPolicy": "Never",
                 "securityContext": {"privileged": True}}
    agent = {"serviceAccountName": account, "containers": [container], "volumes": volumes,
             "automountServiceAccountToken": False, "terminationGracePeriodSeconds": 0}
    if profile["kind"] == "virt-handler":
        agent["hostPID"] = True
        agent["initContainers"] = [dict(container, name="virt-launcher")]
        container["volumeMounts"] = [{"name": "idr-pci", "mountPath": "/sys/bus/pci/devices", "readOnly": True}]
    apply({"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": name}, "spec": {
        "selector": {"matchLabels": pod_labels},
        "template": {"metadata": {"annotations": approved, "labels": pod_labels}, "spec": agent}}})
    report("ds/" + name, {"observedGeneration": read("ds/" + name)["metadata"]["generation"],
                          "currentNumberScheduled": 1, "desiredNumberScheduled": 1, "updatedNumberScheduled": 1,
                          "numberReady": 1, "numberAvailable": 1, "numberMisscheduled": 0})


with subtest("Only approved host paths and identities, no withdrawal with an attached volume"):
    east.succeed("systemctl freeze pool-kubelet")
    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "providers", "revision": ""}
    config_file = east.succeed("systemctl cat controller | grep -o '/nix/store/[^ ]*-drain-controller.json' | head -1").strip()
    profiles = json.loads(east.succeed("cat " + config_file))["managedInfrastructure"]
    plugin = "csi-rbd-nodeplugin"
    handler = "virt-handler"
    for name in (plugin, handler):
        profile = profiles["default/" + name]
        provider_template(name, profile)
        provider_pod(name, profile, "-initial", name == plugin)
    ticket["revision"] = provider_rpc("Probe", "Offer")
    assert "host paths" in provider_rpc("Begin", "Refused")
    east.succeed(ctl + "delete pod/" + plugin + "-initial")
    provider_pod(plugin, profiles["default/" + plugin], "-initial")
    podref = "pod/" + plugin + "-initial"
    patch(podref, {"spec": {"tolerations": read(podref)["spec"].get("tolerations", []) + [{"operator": "Exists"}]}})
    assert "tolerates" in provider_rpc("Begin", "Refused")
    east.succeed(ctl + "delete pod/" + plugin + "-initial")
    provider_pod(plugin, profiles["default/" + plugin], "-initial")
    hard = {"requiredDuringSchedulingIgnoredDuringExecution": [{"labelSelector": selector, "topologyKey": "kubernetes.io/hostname"}]}
    template["spec"] = dict(spec, volumes=[], affinity={"podAntiAffinity": hard})
    apply(replica)
    ref = owner("apps/v1", "ReplicaSet", "fixture", read("rs/fixture")["metadata"]["uid"])
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "constrained", "labels": labels, "ownerReferences": [ref]},
           "spec": dict(spec, volumes=[], nodeName=source, terminationGracePeriodSeconds=0)})
    assert "anti-affinity" in provider_rpc("Begin", "Refused")
    assert not turn() and read("pod/constrained")["metadata"]["uid"]
    east.succeed(ctl + "delete pod/constrained")
    driver = profiles["default/" + plugin]["driver"]
    patch("node/" + source, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    patch("csinode/" + source, {"spec": {"drivers": [{"name": driver, "nodeID": source}]}})
    capacities = {"devices.kubevirt.io/" + name: "1k" for name in ("kvm", "vhost-net", "tun")}
    capacities["test.idr/edu"] = "2"
    report("node/" + source, {"capacity": capacities, "allocatable": capacities})
    # Only this worker's Pod counts. One of an earlier template has to be Ready.
    report("ds/" + handler, {"updatedNumberScheduled": 0})
    for revision in ("2", "3"):
        patch("ds/" + handler, {"spec": {"template": {"metadata": {"annotations": {"idr.test/revision": revision}}}}})
    assert "controller to observe" in provider_rpc("Begin", "Waiting")
    report("ds/" + handler, {"observedGeneration": read("ds/" + handler)["metadata"]["generation"]})
    report("pod/" + handler + "-initial", {"conditions": [dict(ready, status="False")]})
    assert "ready Pod of DaemonSet default/" + handler in provider_rpc("Begin", "Waiting")
    report("pod/" + handler + "-initial", {"conditions": [ready]})
    # A Pod of the template before an update waits for its rollout.
    containers = read("ds/" + handler)["spec"]["template"]["spec"]["containers"]
    for image, tag in (("local.test/missing:v2", "Waiting"), (containers[0]["image"], "Held")):
        patch("ds/" + handler, {"spec": {"template": {"spec": {"containers": [dict(containers[0], image=image)]}}}})
        report("ds/" + handler, {"observedGeneration": read("ds/" + handler)["metadata"]["generation"]})
        reason = provider_rpc("Begin", tag)
        assert tag == "Held" or "rollout of DaemonSet default/" + handler in reason, reason
    provider_rpc("Step", "CheckDaemons")
    assert not read("node/" + source)["spec"].get("taints")
    apply({"apiVersion": "storage.k8s.io/v1", "kind": "VolumeAttachment", "metadata": {"name": "retained"},
           "spec": {"attacher": driver, "nodeName": source, "source": {"persistentVolumeName": "disk"}}})
    assert "detachment" in provider_rpc("Withdraw", "Waiting")
    east.succeed(ctl + "delete volumeattachment retained")
    apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "providers"},
           "spec": {"minAvailable": 2, "selector": {}}})
    assert "disruption budget" in provider_rpc("Withdraw", "Waiting")
    east.succeed(ctl + "delete pdb providers")
    for _ in range(2):
        provider_rpc("Step", "CheckDaemons")
        provider_rpc("Withdraw", "Held")
        provider_rpc("Step", "Held")
    lingering = {"apiVersion": "storage.k8s.io/v1", "kind": "VolumeAttachment", "metadata": {"name": "late"},
                 "spec": {"attacher": driver, "nodeName": source, "source": {"persistentVolumeName": "late-disk"}}}
    apply(lingering)
    assert "detachment" in provider_rpc("Step", "Waiting")
    east.succeed(ctl + "delete volumeattachment late")
    provider_rpc("Step", "Empty")
    apply(lingering)
    assert "still attached" in provider_rpc("Confirm", "Fault")
    east.succeed(ctl + "delete volumeattachment late")
    provider_rpc("Confirm", "Empty")

with subtest("Both providers must recover with fresh device and driver reports"):
    provider_rpc("Restore", "Waiting")
    for name in (plugin, handler):
        provider_pod(name, profiles["default/" + name], "-new")
    patch("csinode/" + source, {"spec": {"drivers": []}})
    provider_rpc("Restore", "Waiting")
    patch("csinode/" + source, {"spec": {"drivers": [{"name": driver, "nodeID": source}]}})
    provider_rpc("Restore", "Waiting")
    patch("node/" + source, {"metadata": {"annotations": {"kubevirt.io/heartbeat": now()}}})
    capacities["test.idr/edu"] = "1"
    report("node/" + source, {"capacity": capacities, "allocatable": capacities,
                              "conditions": [dict(ready, lastHeartbeatTime=now(), lastTransitionTime=now())]})
    assert "device plugin capacity" in provider_rpc("Restore", "Waiting")
    capacities["test.idr/edu"] = "2"
    report("node/" + source, {"capacity": capacities, "allocatable": capacities})
    proofs = provider_rpc("Restore", "CheckProviders")
    assert any("device-plugins/kubevirt-test.idr-edu.sock" in p[3] for p in proofs)
    assert "absent" not in str(proofs)
    assert len(proofs) == 2 and all("new" in p[2][0] and p[3] for p in proofs)
    assert turn() and read("node/" + source)["spec"]["unschedulable"]
    # Simulate the API denying the uncordon after the release CAS.
    authority = "clusterrole/idr-worker-drain"
    grants = read(authority)["rules"]
    patch(authority, {"rules": [dict(r, verbs=[v for v in r["verbs"] if v != "patch"]) for r in grants]})
    can_patch = ctl + "auth can-i --as=blue:drain patch nodes"
    east.wait_until_succeeds('test "$(' + can_patch + ' || true)" = no', timeout=20)
    provider_rpc("Finish", "Fault", proofs)
    assert "Releasing" in turn()
    east.succeed("systemctl restart controller")
    patch(authority, {"rules": grants})
    east.wait_until_succeeds(can_patch, timeout=20)
    plugin_pod = "pod/" + plugin + "-new"
    containers = read(plugin_pod)["status"]["containerStatuses"]
    containers[0]["containerID"] = "containerd://changed"
    report(plugin_pod, {"containerStatuses": containers})
    renewed = provider_rpc("Restore", "CheckProviders")
    assert renewed != proofs and "changed" in str(renewed)
    provider_rpc("Finish", "Waiting", proofs)
    assert read("node/" + source)["spec"]["unschedulable"]

with subtest("The host only finishes with providers that listen in the mount view of this worker's kubelet"):
    files = json.loads(east.succeed("cat /etc/worker-runtime.json"))
    runtime = files["program"]
    description = "/run/idr-kubernetes-runtime/pool.json"
    sandboxes = []
    for name in (plugin + "-new", handler + "-new"):
        pod = read("pod/" + name)
        metadata = {"name": name, "namespace": "default", "uid": pod["metadata"]["uid"], "attempt": 0}
        kubernetes = {"io.kubernetes.pod.uid": metadata["uid"]}
        sandbox = {"metadata": metadata, "labels": kubernetes, "log_directory": "/run/provider-logs",
                   "linux": {"cgroup_parent": "system.slice", "security_context": {"namespace_options": {"network": 2}}}}
        statuses = pod["status"]["containerStatuses"]
        container = {"metadata": {"name": statuses[0]["name"]}, "labels": kubernetes,
                     "image": {"image": "local.test/probe:v1"}, "log_path": name + ".log"}
        put(east, "/run/sandbox.json", sandbox)
        put(east, "/run/container.json", container)
        sandboxes.append(east.succeed("mkdir -p /run/provider-logs", cri + "runp /run/sandbox.json").split()[-1])
        created = east.succeed(cri + f"create --no-pull {sandboxes[-1]} /run/container.json /run/sandbox.json").strip()
        east.succeed(cri + "start " + created)
        statuses[0]["containerID"] = "containerd://" + created
        report("pod/" + name, {"containerStatuses": statuses})
    # The frozen kubelet and the simulated handler still have to look alive.
    renewal = f"""while sleep 3; do
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        {ctl} annotate --overwrite node/{source} kubevirt.io/heartbeat=$now
        {ctl} patch lease/{source} -n kube-node-lease --type=merge -p '{{"spec":{{"renewTime":"'${{now%Z}}.000000Z'"}}}}'
    done"""
    east.succeed("systemd-run --unit=renewal --expand-environment=no -E PATH=/run/current-system/sw/bin /run/current-system/sw/bin/sh -c " + shlex.quote(renewal))

    system = east.succeed("readlink -f /run/current-system").strip()
    bundle = east.succeed("readlink /nix/var/nix/gcroots/idr-kubernetes-drain/pool").strip()
    put(east, "/var/lib/idr-kubernetes-drain/operation", {"version": 1, "state": {
        "parts": [{"ticket": ticket, "prior": [["pool", bundle]]}], "away": [], "previous": system, "target": system,
        "coupled": False, "reboot": False, "stage": "Opening"}})

    # Each wait logs a new reason once, so the last line is the current one.
    def waiting(reason):
        east.wait_until_succeeds(f"journalctl -u recover -o cat | tail -1 | grep -F {shlex.quote(reason)}", timeout=60)
        assert turn() and read("node/" + source)["spec"]["unschedulable"]

    def start_runtime(isolation):
        east.succeed(f"{runtime} reserve {files[isolation]}")
        if isolation == "host":
            east.succeed(f"{runtime} host {files[isolation]}")
        else:
            east.succeed(f"systemd-run --unit=keeper -p Type=notify -p NotifyAccess=main -p KillMode=process {runtime} namespaces {files[isolation]}")

    paths = " ".join("/var/lib/kubelet/" + s for s in sum((p[3] for p in renewed), []))
    nsenter = east.succeed("readlink -f $(which nsenter)").strip()

    def worker_listeners():
        pid = json.loads(east.succeed("cat " + description))["init"]["pid"]
        east.succeed(f"systemd-run --unit=worker-listeners {nsenter} -t {pid} -U -m -p -n -i -u -- {files['listener']} {paths}")

    unreachable, verified = "Network.Socket.connect", "/run/hold"
    # Passing the proofs leads to the readiness command, which this fails.
    east.succeed("touch /run/hold", "systemd-run --unit=recover /run/current-system/sw/bin/idr-kubernetes-drain recover")
    waiting(description)
    start_runtime("host")
    waiting(unreachable)
    leader = east.succeed("systemctl show pool-kubelet -p MainPID --value").strip()
    east.succeed(f"systemd-run --unit=host-listeners {nsenter} -t {leader} -m {files['listener']} {paths}")
    waiting(verified)
    # The sockets on the host are no evidence for a worker with its own view.
    east.succeed(f"{runtime} stop {files['host']}")
    waiting(description)
    start_runtime("userNamespace")
    waiting(unreachable)
    worker_listeners()
    waiting(verified)
    # Another process with the PID of the init, or another worker.
    for change, reason in [(".init.startTime += 1", "has ended"), (".node = \"other\"", "another worker")]:
        east.succeed(f"cp {description} /run/described", f"jq '{change}' /run/described > /run/altered && mv /run/altered {description}")
        waiting(reason)
        east.succeed(f"mv /run/described {description}")
        waiting(verified)
    # A dead init leaves its description when the keeper died first.
    init = json.loads(east.succeed("cat " + description))["init"]["pid"]
    east.succeed("systemctl kill -s KILL --kill-whom=main keeper", f"kill -9 {init}", f"test -e {description}")
    waiting(unreachable)
    east.succeed("systemctl reset-failed keeper worker-listeners || true")
    start_runtime("userNamespace")
    worker_listeners()
    waiting(verified)
    east.succeed("rm /run/hold")
    east.wait_until_succeeds("systemctl show recover -p ActiveState --value | grep -x inactive", timeout=60)
    assert not turn() and not read("node/" + source)["spec"].get("unschedulable")
    # The keeper leaves its namespaces to the next start while processes run in them.
    east.succeed("systemctl stop worker-listeners host-listeners renewal", "systemctl stop keeper", f"test ! -e {description}")
    for sandbox in sandboxes:
        east.succeed(cri + "rmp -f " + sandbox)
    east.succeed(ctl + f"delete pod/{handler}-new pod/{plugin}-new", "systemctl thaw pool-kubelet")
