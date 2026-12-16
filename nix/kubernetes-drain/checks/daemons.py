with subtest("Withdraw managed DaemonSets through eviction only after the application moves"):
    east.succeed(ctl + f"""patch node {east_node} --type=merge -p '{{"spec":{{"taints":null}}}}'""",
                 ctl + f"label node {east_node} daemon=yes",
                 ctl + "cordon other.222222222222.mesh west.222222222222.mesh",
                 "systemctl start manager scheduler")
    helper_labels = {"app": "helper"}
    surge = {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 1, "maxUnavailable": 0}}

    def helper(path):
        state = {"name": "state", "hostPath": {"path": path, "type": "DirectoryOrCreate"}}
        return {"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "helper"},
                "spec": {"selector": {"matchLabels": helper_labels}, "updateStrategy": surge,
                         "template": {"metadata": {"labels": helper_labels,
                                                   "annotations": {"idr.io/daemon-maintenance": "true",
                                                                   "idr.io/disposable-empty-dir": "true"}},
                                      "spec": dict(spec, nodeSelector={"daemon": "yes"},
                                                   volumes=[{"name": "work", "emptyDir": {}}, state])}}}

    apply(helper("/run/elsewhere"))
    east.succeed(ctl + "rollout status ds/helper --timeout=45s")
    # Only the host paths that the controller lists for it can stay on the worker.
    ticket["revision"] = volume_rpc("Probe", "Offer")
    assert "host paths" in volume_rpc("Begin", "Refused")
    assert not turn()
    apply(helper("/run/helper"))
    east.wait_until_succeeds(ctl + """get pods -l app=helper -o json | jq -e '
        .items | length == 1 and any(.[0].spec.volumes[]; .hostPath.path == "/run/helper")'""", timeout=45)
    east.succeed(ctl + "rollout status ds/helper --timeout=45s")
    original = east.succeed(ctl + "get pods -l app=helper -o jsonpath='{.items[0].metadata.uid}'")
    # No declaration or maintenance annotation for a stateless DaemonSet.
    plain = {"app": "plain"}
    apply({"apiVersion": "apps/v1", "kind": "DaemonSet", "metadata": {"name": "plain"},
           "spec": {"selector": {"matchLabels": plain}, "template": {
               "metadata": {"labels": plain}, "spec": dict(spec, nodeSelector={"daemon": "yes"}, volumes=[])}}})
    east.succeed(ctl + "rollout status ds/plain --timeout=45s")
    plain_uid = ctl + "get pods -l app=plain -o jsonpath='{.items[0].metadata.uid}'"
    previous = east.succeed(plain_uid)
    template["metadata"]["annotations"] = {"idr.io/disposable-empty-dir": "true"}
    # Only the new revision will be able to start off the cordoned worker.
    pinned = dict(template, spec=dict(spec, nodeSelector={"daemon": "yes"}))
    apply(dict(replica, kind="Deployment", spec=dict(replica["spec"], template=pinned)))
    east.wait_until_succeeds(ctl + "get pods -l app=fixture -o json | jq -e '.items | length == 1'")
    east.succeed(ctl + "wait --for=condition=Ready pod -l app=fixture --timeout=40s")
    fixture_pods = ctl + "get pods -l app=fixture -o json"
    first = json.loads(east.succeed(fixture_pods))["items"][0]["metadata"]
    absent_labels = {"app": "absent"}
    absent = dict(spec, containers=[dict(spec["containers"][0], image="local.test/absent:v1")])
    apply({"apiVersion": "apps/v1", "kind": "ReplicaSet", "metadata": {"name": "absent"},
           "spec": {"replicas": 1, "selector": {"matchLabels": absent_labels},
                    "template": {"metadata": {"labels": absent_labels, "annotations": template["metadata"]["annotations"]}, "spec": absent}}})
    absent_pods = ctl + "get pods -l app=absent -o jsonpath="
    east.wait_until_succeeds(absent_pods + "'{.items[*].status.containerStatuses[0].state.waiting.reason}' | grep -x ErrImageNeverPull", timeout=45)
    east.succeed(ctl + """patch node west.222222222222.mesh --type=merge -p '{"spec":{"taints":null,"unschedulable":false}}'""")
    for name, selected in (("protect-helper", helper_labels), ("protect-fixture", labels)):
        apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": name},
               "spec": {"minAvailable": 1, "selector": {"matchLabels": selected}}})
    # A new template's Pod waits for this worker's switch, as for an image
    # that it brings, here through a readiness gate. The old Pod stays. Its
    # template returned once in between, which left its generation behind.
    helper_uids = ctl + "get pods -l app=helper -o jsonpath='{.items[*].metadata.uid}'"

    def gate(gates, pods):
        change = {"spec": {"template": {"spec": {"readinessGates": gates}}}}
        east.succeed(ctl + "patch ds/helper --type=merge -p " + shlex.quote(json.dumps(change)))
        east.wait_until_succeeds(helper_uids + f" | wc -w | grep -x {pods}", timeout=30)

    switched = [{"conditionType": "idr.test/switched"}]
    for gates, pods in ((switched, 2), (None, 1)):
        gate(gates, pods)
    east.succeed("systemd-run --unit=drain-agents " + switch("sync"))
    east.wait_until_succeeds("journalctl -u drain-agents | grep 'disruption budget for fixture-'", timeout=60)
    # The Pod without its image has left, although its successor lacks it too.
    east.wait_until_succeeds(absent_pods + "'{.items[*].spec.nodeName}' | grep -x west.222222222222.mesh", timeout=30)
    # The new template reaches the worker during its drain.
    gate(switched, 2)
    east.wait_until_succeeds("journalctl -u drain-agents | grep 'A rollout replaced DaemonSet Pods'", timeout=30)
    # A cancelled drain returns the worker without waiting for the new Pod.
    east.succeed("systemctl stop drain-agents", "idr-kubernetes-drain recover")
    assert not turn() and original in east.succeed(helper_uids).split()
    east.succeed(ctl + f"get node {east_node} -o json | jq -e '.spec.unschedulable != true'")
    east.succeed(ctl + "delete pdb protect-fixture", "systemd-run --unit=drain-again " + switch("sync"))
    east.wait_until_succeeds(ctl + "get cm -n kube-system idr-worker-drain -o jsonpath='{.data.operation}'"
                             + f""" | grep 'Pending' | grep '{first["uid"]}'""", timeout=60)
    east.wait_until_succeeds(fixture_pods + f""" | jq -e '.items | length == 1 and
        .[0].metadata.uid != "{first["uid"]}" and .[0].status.phase == "Pending"'""", timeout=40)
    east.succeed(ctl + """patch deploy/fixture --type=merge -p '{"spec":{"template":{"spec":{"nodeSelector":null}}}}'""",
                 ctl + "rollout status deploy/fixture --timeout=45s")
    east.wait_until_succeeds(collect + "journalctl -u drain-again | grep 'disruption budget for helper-'", timeout=105)
    assert original and original in east.succeed(helper_uids).split()
    # The gated Pod leaves with its template.
    gate(None, 1)
    east.succeed(ctl + "wait --for=condition=Ready pod -l app=fixture --timeout=15s")
    moved = json.loads(east.succeed(fixture_pods))["items"]
    assert len(moved) == 1 and "west." in moved[0]["spec"]["nodeName"]
    assert moved[0]["metadata"]["ownerReferences"][0]["uid"] != first["ownerReferences"][0]["uid"]
    east.succeed(ctl + "delete pdb protect-helper")
    # A DaemonSet that leaves while its worker is away has no Pod to wait for.
    east.wait_until_succeeds(collect + helper_uids + " | wc -w | grep -x 0", timeout=120)
    east.succeed(ctl + "delete ds helper")
    east.wait_until_succeeds(collect + "systemctl show drain-again -p ActiveState --value | grep -x inactive", timeout=210)
    assert not turn()
    east.succeed(ctl + "rollout status ds/plain --timeout=45s")
    assert previous and previous != east.succeed(plain_uid)
    # The fixture has no garbage collector to remove the last Pod.
    east.succeed(ctl + "delete ds plain", ctl + "delete pods -l app=plain --timeout=30s")
    east.succeed("journalctl -u controller | grep 'returns without its Pod'", ctl + "delete rs absent")

with subtest("A rollback goes ahead when the new generation leaves the Node not Ready"):
    apply(helper("/run/helper"))
    east.wait_until_succeeds(helper_uids + " | wc -w | grep -x 1", timeout=30)
    east.succeed(ctl + "rollout status ds/helper --timeout=45s", "touch /run/hold",
                 "systemd-run --unit=unready /run/booted-system/bin/switch-to-configuration test")
    east.wait_until_succeeds(collect + "jq -e '.state.stage == \"Opening\"' /var/lib/idr-kubernetes-drain/operation", timeout=150)
    east.wait_until_succeeds(helper_uids + " | wc -w | grep -x 1", timeout=60)
    assert "Restoring" in turn()
    # Stands in for a generation that breaks the Pod network. The activation
    # of the previous one puts the file back.
    east.succeed("rm /etc/cni/net.d/10-loopback.conflist",
                 ctl + f"wait --for=condition=Ready=false node/{east_node} --timeout=60s",
                 "systemctl stop unready", "systemctl start pool-kubelet", "rm /run/hold",
                 "systemd-run --unit=reverse " + switch("sync"))
    east.wait_until_succeeds(collect + "systemctl show reverse -p ActiveState --value | grep -x inactive", timeout=150)
    assert not turn()
    east.succeed(ctl + f"get node {east_node} -o json | jq -e '.spec.unschedulable != true'",
                 ctl + "rollout status ds/helper --timeout=45s", ctl + "delete ds helper")
