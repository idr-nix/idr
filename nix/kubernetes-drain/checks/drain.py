with subtest("Only the approved starting taint is removed after readiness"):
    east.succeed(ctl + f"taint node {east_node} idr.io/worker-starting:NoSchedule unrelated=true:NoSchedule")
    east.succeed("touch /run/hold")
    east.fail("idr-kubernetes-drain admit pool")
    east.succeed("rm /run/hold", "idr-kubernetes-drain admit pool", "idr-kubernetes-drain admit pool")
    east.succeed(ctl + f"get node {east_node} -o json | jq -e '[.spec.taints[].key] | contains([\"unrelated\"]) and (contains([\"idr.io/worker-starting\"]) | not)'")
    east.succeed(ctl + f"taint node {east_node} unrelated-")

with subtest("Without Pod isolation the controller cannot change a DaemonSet"):
    east.fail(ctl + "auth can-i patch daemonsets -A --as=blue:drain")
    east.fail(ctl + "get configmap -n kube-system idr-pod-isolation")

with subtest("Dry checks and unsupported deferral do not take a turn"):
    first = incarnation(east)
    east.fail(switch("sync", "dry-activate"))
    # A boot applies the change when the worker starts.
    east.succeed("idr-kubernetes-drain check $(readlink -f /run/booted-system/specialisation/sync) boot")
    code, output = east.execute(switch("blocked") + " 2>&1")
    assert code and "nonzero or null idr.kubernetes-drain.rolling.wait" in output, output
    assert not turn() and first == incarnation(east)

with subtest("Reject an impostor and refuse a stale UID"):
    def fault(message):
        return f"jq -e '.state[1] | .tag == \"Fault\" and (.contents | contains(\"{message}\"))' /var/lib/idr-kubernetes-drain/pool.reply"

    def ask(asking):
        message = {"ticket": {"bindings": [asking], "operation": "impostor", "revision": ""}, "action": "Probe", "claims": {}}
        put(west, "/var/lib/idr-kubernetes-drain/pool.request", {"version": 1, "state": ["asked", ["pool"], message]})

    west.succeed("cd /run && mv pool-keys original && cp -r sibling-keys pool-keys")
    ask(binding)
    west.succeed("systemctl start pool-drain-rpc", fault("could not verify this worker"))
    east.wait_until_succeeds("journalctl -u controller | grep 'Invalid worker signature'", timeout=20)
    west.succeed("cd /run && mv pool-keys wrong && mv original pool-keys")
    stale = dict(binding, nodeUID="replaced")
    def bind_uid(value):
        obj = json.loads(east.succeed(ctl + f"get configmap -n {registry} workers.node.{node} -o json"))
        fields = json.loads(obj["data"]["worker.json"])
        obj["data"]["worker.json"] = json.dumps(dict(fields, nodeUID=value))
        put(east, "/run/rebind", obj)
        east.succeed(ctl + "replace -f /run/rebind")

    bind_uid("replaced")
    put(west, f"{pki}/{node}", stale)
    ask(stale)
    west.succeed("systemctl start pool-drain-rpc", fault("no longer owns this Node UID"))
    bind_uid(uid)
    put(west, f"{pki}/{node}", binding)
    assert not turn()

with subtest("An unrelated service failure must fail the deployment even in background mode"):
    west.fail(switch("fail"))
    west.succeed("systemctl is-failed ordinary", "systemctl reset-failed ordinary", "/run/booted-system/bin/switch-to-configuration test")
    assert not turn()

with subtest("A real ReplicaSet Pod with emptyDir blocks without application opt-in"):
    metadata = {"name": "work", "labels": labels}
    apply(replica)
    rid = east.succeed(ctl + "get rs fixture -o jsonpath='{.metadata.uid}'").strip()
    metadata["ownerReferences"] = [{"apiVersion": "apps/v1", "kind": "ReplicaSet", "name": "fixture", "uid": rid, "controller": True}]
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": metadata, "spec": dict(spec, nodeName=east_node)})
    east.succeed(ctl + "wait --for=condition=Ready pod/work --timeout=45s")
    # A terminating Pod, listed first, does not hide the refusal of another.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "stuck", "finalizers": ["idr.test/hold"]},
           "spec": dict(spec, nodeName=east_node)})
    east.succeed(ctl + "delete pod stuck --wait=false")
    code, output = east.execute(switch("sync") + " 2>&1")
    assert code and "emptyDir" in output, output
    assert not turn() and first == incarnation(east)
    template["metadata"]["annotations"] = {"idr.io/disposable-empty-dir": "true"}
    apply(replica)
    east.succeed(ctl + "annotate pod work idr.io/disposable-empty-dir=true")

with subtest("A launcher marker still blocks ordinary eviction after controller adoption"):
    east.succeed(ctl + "label pod work kubevirt.io=virt-launcher")
    code, output = east.execute(switch("sync") + " 2>&1")
    assert code and "KubeVirt" in output, output
    assert not turn() and first == incarnation(east)
    east.succeed(ctl + "label pod work kubevirt.io-")

with subtest("PDB refusal blocks two overlapping hosts, then GC and readiness precede release"):
    apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "keep"},
           "spec": {"minAvailable": 1, "selector": selector}})
    # A finished Pod of any owner leaves first. A terminating one delays the turn.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "finished"},
           "spec": dict(spec, nodeName=east_node, restartPolicy="Never", activeDeadlineSeconds=1)})
    east.wait_until_succeeds(ctl + "get pod finished -o jsonpath='{.status.phase}' | grep -x Failed", timeout=60)
    east.succeed(ctl + "scale rs fixture --replicas=0", "touch /run/hold", "systemd-run --unit=roll " + switch("sync"))
    east.wait_until_succeeds("journalctl -u roll | grep 'Waiting for Pod default/stuck to terminate'", timeout=30)
    assert not turn() and first == incarnation(east)
    # So does a running Job Pod, until it finishes, without a cordon.
    job = {"apiVersion": "batch/v1", "kind": "Job", "name": "task", "uid": "0f8b6a52-6a8e-4c55-8d6f-3c1f2e0d9a11", "controller": True}
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "task", "ownerReferences": [job]},
           "spec": dict(spec, nodeName=east_node, restartPolicy="Never", activeDeadlineSeconds=10)})
    east.succeed(ctl + """patch pod stuck --type=merge -p '{"metadata":{"finalizers":null}}'""")
    east.wait_until_succeeds("journalctl -u roll | grep 'of Job task to finish'", timeout=30)
    assert not turn() and first == incarnation(east)
    assert not json.loads(east.succeed(ctl + f"get node {east_node} -o json"))["spec"].get("unschedulable")
    # A Pod that its controller is about to remove also delays it. No
    # controller manager runs here to remove it. Once the Pod has changed, it
    # is judged again at once.
    east.wait_until_succeeds("journalctl -u roll | grep 'Waiting for ReplicaSet fixture to remove Pod default/work'", timeout=60)
    assert not turn() and first == incarnation(east)
    east.succeed(ctl + "scale rs fixture --replicas=1", ctl + "annotate pod work idr.test/judge=again")
    east.wait_until_succeeds("journalctl -u roll | grep 'disruption budget'", timeout=60)
    assert east_node in turn() and first == incarnation(east)
    east.fail(ctl + "get pod finished", ctl + "get pod task")
    # A deployment can also restart the controller. Here between two requests:
    # an eviction whose answer got lost would be awaited for 90 seconds.
    east.succeed("systemctl kill -s STOP roll", "sleep 2", "systemctl stop controller", "systemctl kill -s CONT roll")
    east.wait_until_succeeds("journalctl -u roll | grep 'Asking the drain controller again'", timeout=20)
    east.succeed("systemctl start controller")
    west_before = incarnation(west)
    sibling_link = "/nix/var/nix/gcroots/idr-kubernetes-drain/sibling"
    old_path = west.succeed(f"readlink {sibling_link}").strip()
    sibling_id = west.succeed("systemctl show sibling-kubelet -p InvocationID --value")
    output = west.succeed(switch("bounded") + " 2>&1", timeout=30)
    assert "Queued the budget of pool after waiting for a turn" in output, output
    west.succeed("grep 'new host' /etc/unrelated")
    # While east holds the turn, the identical rebuild is adopted and
    # the different budget is queued.
    assert east_node in turn() and old_path != west.succeed(f"readlink {sibling_link}").strip()
    west.succeed(f"diff -r {old_path} {sibling_link}")
    assert sibling_id == west.succeed("systemctl show sibling-kubelet -p InvocationID --value")
    west.wait_until_succeeds("idr-kubernetes-drain status | grep waiting", timeout=20)
    metrics = "/var/lib/idr-kubernetes-drain/pool.prom"
    west.succeed(f"grep -Fx 'idr_kubernetes_worker_bundle_selected 0' {metrics}")
    assert west_before == incarnation(west)
    east.succeed(ctl + "get pod work", ctl + "delete pdb keep")
    east.wait_until_succeeds(collect + "test -n \"$(systemctl show pool-kubelet -p InvocationID --value)\" && "
                            f"test \"$(systemctl show pool-kubelet -p InvocationID --value)\" != {first}", timeout=110)
    assert east_node in turn() and west_before == incarnation(west)
    east.succeed("rm /run/hold")
    east.wait_until_succeeds("idr-kubernetes-drain status | grep ready", timeout=35)
    west.wait_until_succeeds("idr-kubernetes-drain status | grep pool | grep ready", timeout=45)
    assert not turn() and west_before != incarnation(west)
    west.succeed(f"grep -Fx 'idr_kubernetes_worker_bundle_selected 1' {metrics}")
    east.wait_until_succeeds(ctl + "get node west.222222222222.mesh -o json | jq -e '.status.capacity.pods == \"57\"'", timeout=25)
    east.fail(ctl + "get pod work")
    east.succeed(ctl + "get nodes -o json | jq -e 'all(.items[]; .spec.unschedulable != true)'")


with subtest("Restore the prior bundle and roll back a closed turn to wait=0"):
    # A held turn can roll back only to the generation it left.
    west.succeed(switch("async"))
    sibling = west.succeed("systemctl show sibling-kubelet -p InvocationID --value")
    selected = west.succeed("readlink /nix/var/nix/gcroots/idr-kubernetes-drain/pool")
    west.fail(switch("failedBundle"))
    assert "west." in turn()
    west.succeed(f"""grep -Fx 'idr_kubernetes_worker_maintenance_result{{result="failed"}} 1' {metrics}""")
    west.succeed(switch("async"))
    assert not turn()
    assert west.succeed("readlink /nix/var/nix/gcroots/idr-kubernetes-drain/pool") == selected
    west.succeed("rm -f /run/published")
    west.fail(switch("failedHost"))
    assert "west." in turn()
    west.fail("test -e /run/published")
    west.succeed("systemctl reset-failed ordinary", switch("async"))
    assert not turn() and sibling == west.succeed("systemctl show sibling-kubelet -p InvocationID --value")
    west.succeed("test -e /run/published")

with subtest("Post-recovery publication failure reaches the deployment"):
    west.succeed("rm /run/published", "touch /run/reject-publish")
    west.fail(switch("sync"))
    west.succeed("test -e /run/published", "systemctl is-failed publisher", "rm /run/reject-publish", "systemctl reset-failed publisher")
    assert not turn()
    west.succeed(switch("async"))
    assert not turn()

with subtest("A deployment awaits a rollout only after its turn, and leaves the host usable"):
    # The turn waits for a kubelet that a start condition holds back.
    west.succeed("systemctl stop pool-kubelet", "touch /run/hold-pool-kubelet", "systemctl start pool-kubelet",
                 "systemctl show pool-kubelet -p Result --value | grep -x exec-condition")
    west.succeed("touch /run/hold-rollout", "rm /run/published", "systemd-run --unit=waited " + switch("sync"))
    west.wait_until_succeeds("journalctl -u waited | grep 'start condition of pool-kubelet'", timeout=30)
    assert not turn()
    # It waits on while the kubelet that the condition lets go starts.
    west.succeed("touch /run/slow-pool-kubelet", "rm /run/hold-pool-kubelet", "systemctl start --no-block pool-kubelet")
    west.wait_until_succeeds("journalctl -u waited | grep 'Waiting for pool-kubelet.service to start'", timeout=30)
    assert not turn()
    west.succeed("rm /run/slow-pool-kubelet")
    west.wait_until_succeeds("systemctl show rollout -p ActiveState --value | grep -x activating", timeout=90)
    assert not turn()
    west.succeed("test -e /run/published", "flock --wait 1 /run/idr-kubernetes-drain.lock true", "systemctl is-active waited pool-kubelet")
    west.succeed("touch /run/reject-rollout", "rm /run/hold-rollout")
    west.wait_until_succeeds("systemctl is-failed waited", timeout=20)
    west.succeed("journalctl -u waited | grep 'back in service, but rollout.service failed'", "rm /run/reject-rollout",
                 "systemctl is-active pool-kubelet", "systemctl reset-failed waited rollout", switch("async"))
    assert not turn()

with subtest("An interrupted readiness wait retains the ticket through controller restart"):
    west.succeed("touch /run/hold", "rm -f /run/published",
                 "systemd-run --unit=interrupted " + switch("sync"))
    west.wait_until_succeeds("jq -e '.state.stage == \"Opening\"' /var/lib/idr-kubernetes-drain/operation", timeout=55)
    saved_turn = turn()
    assert "west." in saved_turn
    west.succeed("systemctl stop interrupted", "systemctl start pool-kubelet")
    east.succeed("systemctl restart controller")
    assert saved_turn == turn()
    west.succeed("test ! -e /run/published", "rm /run/hold", "idr-kubernetes-drain recover", "test -e /run/published")
    assert not turn()

with subtest("A shared turn requires independently verified off-host placement"):
    west.fail(switch("group"))
    assert not turn()
    # Each worker proves its machine.
    label = "{.metadata.labels.idr\\.io\\.node-restriction\\.kubernetes\\.io/host}"
    hosts = [east.succeed(ctl + f"get node {node} -o jsonpath='{label}'").strip() for _, _, node in workers]
    assert hosts[0] and hosts[1] == hosts[2] != hosts[0], hosts
    # This fixture has no node lifecycle controller. Drop its startup taint only after observing Ready.
    east.succeed(ctl + f"""patch node {east_node} --type=merge -p '{{"spec":{{"taints":null}}}}'""")

with subtest("Shared capacity follows the live template and cancellation only settles the in-flight eviction"):
    small = dict(spec["containers"][0], resources={"limits": {"cpu": "100m"}})
    # The missing ConfigMap keeps the source Pending while its kubelet goes on renewing the Node's lease.
    app = dict(spec, hostNetwork=False, volumes=[{"name": "later", "configMap": {"name": "later"}}], containers=[small],
               terminationGracePeriodSeconds=0)
    template["spec"] = app
    apply(replica)
    # No scheduler or controller runs here, so nothing creates a replacement yet.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": dict(metadata, name="source"),
           "spec": dict(app, nodeName=workers[2][2])})
    east.succeed(ctl + """get pod source -o json | jq -e '.spec.containers[0].resources.requests.cpu == "100m"'""")
    for changed in (dict(app, containers=[dict(small, resources={"requests": {"cpu": "4"}})]),
                    dict(app, nodeSelector={"storage": "local"})):
        template["spec"] = changed
        apply(replica)
        code, output = west.execute(switch("group") + " 2>&1")
        assert code and ("template" in output or "placement" in output), output
        assert not turn()
    template["spec"] = app
    apply(replica)
    west.succeed("systemd-run --unit=pending " + switch("group"))
    west.wait_until_succeeds("journalctl -u pending | grep 'Ready off-worker replacement'", timeout=40)
    west.succeed("systemctl stop pending")
    east.fail(ctl + "get pod source")
    pending = turn()
    assert "Pending" in pending
    east.succeed("systemctl restart controller")
    assert turn() == pending
    # No successor can start, and the cancel reopens the workers all the same.
    west.succeed("idr-kubernetes-drain recover")
    assert not turn()

with subtest("The shared grant lasts through both restarts"):
    west.succeed("touch /run/hold", "systemd-run --unit=group " + switch("group"))
    east.wait_until_succeeds(ctl + "get nodes -o json | jq -e '[.items[] | select(.spec.unschedulable)] | length == 2'", timeout=45)
    assert "west." in turn() and "other." in turn()
    west.succeed("rm /run/hold")
    west.wait_until_succeeds("test $(idr-kubernetes-drain status | grep -c ready) = 2", timeout=45)
    assert not turn()

with subtest("A drain asks the publisher of a standalone Pod for its successor"):
    # What bootstrap's Pod isolation and a state declaration provide. The test
    # stands in for the publisher.
    east.succeed(ctl + "create -f /etc/replacements.json",
                 ctl + "wait --for=condition=Established crd/podreplacements.idr.io --timeout=30s")
    rbac = "rbac.authorization.k8s.io"
    user = [{"apiGroup": rbac, "kind": "User", "name": "blue:drain"}]
    apply({"apiVersion": "v1", "kind": "List", "items": [
        {"apiVersion": f"{rbac}/v1", "kind": "ClusterRole", "metadata": {"name": "requests"}, "rules": [
            {"apiGroups": ["idr.io"], "resources": ["podreplacements"], "verbs": ["get", "create", "delete"]},
            {"apiGroups": ["idr.io"], "resources": ["podreplacements/status"], "verbs": ["patch"]}]},
        {"apiVersion": f"{rbac}/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "requests"}, "subjects": user,
         "roleRef": {"apiGroup": rbac, "kind": "ClusterRole", "name": "requests"}},
        {"apiVersion": f"{rbac}/v1", "kind": "Role", "metadata": {"name": "publisher"}, "rules": [
            {"apiGroups": ["coordination.k8s.io"], "resources": ["leases"], "resourceNames": ["idr-publisher"], "verbs": ["get"]}]},
        {"apiVersion": f"{rbac}/v1", "kind": "RoleBinding", "metadata": {"name": "publisher"}, "subjects": user,
         "roleRef": {"apiGroup": rbac, "kind": "Role", "name": "publisher"}}]})
    west_node = workers[2][2]
    east.succeed(ctl + f"""patch node {west_node} --type=merge -p '{{"spec":{{"taints":null}}}}'""")
    lone = {"apiVersion": "v1", "kind": "Pod",
            "metadata": {"name": "lone", "labels": {"lone": "true"}, "annotations": {"idr.io/disposable-empty-dir": "true"}}}
    apply(dict(lone, spec=dict(spec, nodeName=east_node)))
    east.succeed(ctl + "wait --for=condition=Ready pod/lone --timeout=45s")
    uid = east.succeed(ctl + "get pod lone -o jsonpath='{.metadata.uid}'").strip()
    def offer(age):
        renewed = east.succeed(f"date -u -d '{age} ago' +%Y-%m-%dT%H:%M:%S.000000Z").strip()
        apply({"apiVersion": "coordination.k8s.io/v1", "kind": "Lease",
               "metadata": {"name": "idr-publisher", "annotations": {"idr.io/pods": json.dumps({"lone": uid})}},
               "spec": {"holderIdentity": "publisher", "leaseDurationSeconds": 150, "renewTime": renewed}})

    offer("1 hour")
    apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "lone"},
           "spec": {"minAvailable": 1, "selector": {"matchLabels": {"lone": "true"}}}})
    east.succeed("systemctl stop controller", "systemd-run --unit=standalone /run/booted-system/bin/switch-to-configuration test")
    # A controller and a publisher that are down delay the turn.
    east.wait_until_succeeds("journalctl -u standalone -o cat | grep '^Cannot reach the drain controller'", timeout=60)
    east.succeed("systemctl start controller")
    east.wait_until_succeeds("journalctl -u standalone | grep 'Waiting for the publisher of standalone Pod default/lone'", timeout=60)
    assert not turn()
    offer("0 seconds")
    east.succeed(ctl + "annotate pod lone idr.test/judge=again")
    request = f"podreplacement drain-{uid}"
    east.wait_until_succeeds(ctl + f"get {request} -o jsonpath='{{.status.phase}}' | grep -x Replacing", timeout=60)
    # The drain asks again with the request that it has made.
    east.wait_until_succeeds("journalctl -u standalone | grep 'disruption budget for lone'", timeout=30)
    east.succeed(ctl + "delete pdb lone")
    east.wait_until_fails(ctl + "get pod lone", timeout=60)
    # The publisher creates the Pod again, which the scheduler would place.
    apply(dict(lone, spec=dict(spec, nodeName=west_node)))
    east.wait_until_succeeds(collect + "systemctl show standalone -p ActiveState --value | grep -x inactive", timeout=120)
    assert east.succeed("systemctl show standalone -p Result --value").strip() == "success"
    east.fail(ctl + f"get {request}")
    assert not turn()
