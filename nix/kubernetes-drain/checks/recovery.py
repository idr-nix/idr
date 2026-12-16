turn_file = "/var/lib/idr-kubernetes-drain/operation"
selection = "readlink /nix/var/nix/gcroots/idr-kubernetes-drain/"


def selected(unit):
    return west.succeed(selection + unit).strip()


def rpc(machine, ticket, action, worker="pool"):
    state = f"/var/lib/idr-kubernetes-drain/{worker}."
    # The kubelet's start triggers capability certification over the same files.
    request = {"version": 1, "state": [action, [worker], {"ticket": ticket, "action": action, "claims": {}}]}
    send = f"echo {shlex.quote(json.dumps(request))} > {state}request && systemctl start {worker}-drain-rpc && cat {state}reply"
    key, reply = json.loads(machine.succeed(f"flock {state}rpc.lock sh -c {shlex.quote(send)}"))["state"]
    assert key == action
    return reply


def ticket(machine, node):
    return {"bindings": [json.loads(machine.succeed(f"cat {pki}/{node}"))], "operation": node, "revision": ""}


def begin(machine, node):
    # Asks again as a worker does, as while a restarted kubelet is not Ready.
    claim = ticket(machine, node)

    def granted(_):
        claim["revision"] = rpc(machine, claim, "Probe").get("contents", "")
        reply = rpc(machine, claim, "Begin")
        assert reply["tag"] in ("Held", "Busy", "Waiting"), reply
        return reply["tag"] == "Held"

    retry(granted, timeout_seconds=30)
    return claim


def cordoned(node):
    return json.loads(east.succeed(ctl + f"get node {node} -o json"))["spec"].get("unschedulable", False)


with subtest("Admission distinguishes pending registration from an invalid binding"):
    path = f"{pki}/{east_node}"
    east.succeed(f"mv {path} {path}.saved")
    assert east.execute("idr-kubernetes-drain admit pool")[0] == 75
    east.succeed(f"echo invalid > {path}")
    assert east.execute("idr-kubernetes-drain admit pool")[0] not in (0, 75)
    east.succeed(f"mv {path}.saved {path}", "idr-kubernetes-drain admit pool")

with subtest("Two maintenance turns overlap only after the first drain, and survive a controller restart"):
    # Give the third Node a separate host identity in this two-machine fixture.
    host_key = "idr.io.node-restriction.kubernetes.io/host"
    third, west_node = workers[1][2], workers[2][2]
    for machine, unit, _ in workers:
        machine.wait_until_succeeds(f"idr-kubernetes-drain certify {unit}", timeout=45)
    original_host = json.loads(east.succeed(ctl + f"get node {third} -o json"))["metadata"]["labels"][host_key]
    east.succeed(switch("parallel"), ctl + f"label node {third} {host_key}=separate --overwrite")
    for _, _, node in workers:
        east.succeed(ctl + f"""patch node {node} --type=merge -p '{{"spec":{{"taints":null}}}}'""")
    first = begin(east, east_node)
    assert rpc(west, ticket(west, west_node), "Probe")["tag"] == "Busy"
    assert rpc(east, first, "Step")["tag"] == "Empty"
    east.succeed("systemctl stop pool-kubelet")
    assert rpc(east, first, "Confirm")["tag"] == "Empty"
    second = begin(west, west_node)
    assert cordoned(east_node) and cordoned(west_node)
    assert len(json.loads(turn())["turns"]) == 2
    east.succeed("systemctl restart controller")

    # The process can be running before its socket accepts connections.
    def still_busy(_):
        reply = rpc(west, ticket(west, third), "Probe", "sibling")
        assert reply["tag"] in ("Waiting", "Busy"), reply
        return reply["tag"] == "Busy"

    retry(still_busy, timeout_seconds=30)
    assert rpc(west, second, "Cancel")["tag"] == "Done"
    assert cordoned(east_node) and not cordoned(west_node)
    assert rpc(west, ticket(west, third), "Probe", "sibling")["tag"] == "Offer"
    east.succeed("systemctl start pool-kubelet")
    retry(lambda _: rpc(east, first, "Finish")["tag"] == "Done", timeout_seconds=60)
    assert not turn() and not cordoned(east_node)
    east.succeed(ctl + f"label node {third} {host_key}={original_host} --overwrite",
                 "/run/booted-system/bin/switch-to-configuration test")

with subtest("A cluster can finish its return while another controller is unreachable"):
    # Model the reboot record of two clusters. The fixture has one real
    # controller. The second transport stays down until the next boot.
    west.succeed("systemctl stop pool-kubelet sibling-kubelet",
                 "systemctl mask --runtime sibling-drain-rpc.service")
    current = west.succeed("readlink -f /run/current-system").strip()
    blocked = ticket(west, third)
    blocked["bindings"][0]["cluster"] = "away"
    parts = [{"ticket": t, "prior": [[unit, selected(unit)]]}
             for t, unit in [(blocked, "sibling"), (ticket(west, west_node), "pool")]]
    interrupted = {"parts": parts, "away": [], "previous": current, "target": current,
                   "coupled": False, "reboot": True, "stage": "Closed"}
    put(west, turn_file, {"version": 1, "state": interrupted})
    west.succeed("systemctl restart --no-block idr-kubernetes-drain-resume")
    west.wait_until_succeeds(f"""jq -e '.state.stage == "Closed" and (.state.parts | length) == 1 and
        .state.parts[0].prior[0][0] == "sibling"' {turn_file} && systemctl is-active pool-kubelet""", timeout=45)
    west.fail("systemctl is-active sibling-kubelet")
    returned = incarnation(west)
    west.succeed("systemctl stop idr-kubernetes-drain-resume",
                 "systemctl unmask --runtime sibling-drain-rpc.service")
    # Substitute the available controller for the missing one in the
    # remaining receipt. The first worker must stay out of this retry.
    pending = json.loads(west.succeed(f"cat {turn_file}"))
    pending["state"]["parts"][0]["ticket"] = ticket(west, third)
    put(west, turn_file, pending)
    west.succeed("systemctl restart idr-kubernetes-drain-resume")
    west.wait_until_succeeds(f"test ! -e {turn_file} && systemctl is-active sibling-kubelet", timeout=60)
    assert incarnation(west) == returned

with subtest("A restart settles a turn that had stopped the worker"):
    before = selected("pool")
    west.succeed("touch /run/stall", "systemd-run --unit=stalled " + switch("stalled"))
    west.wait_until_succeeds("systemctl show stall -p ActiveState --value | grep -x activating", timeout=120)
    west.succeed(f"""jq -e '.state.stage == "Closed"' {turn_file}""")
    assert "west." in turn()
    # The fixture keeps its credentials in /run.
    saved = "/var/lib/fixture-run"
    west.succeed(f"mkdir {saved} && cp -a /run/fixture /run/pool-keys /run/sibling-keys {saved}/", "sync")
    west.crash()
    west.start()
    west.wait_for_unit("multi-user.target")
    west.succeed(f"cp -a {saved}/. /run/", "systemctl start sibling-kubelet")
    west.wait_until_succeeds(f"test -e /run/published && test ! -e {turn_file}", timeout=150)
    assert not turn() and selected("pool") == before
    west.succeed("systemctl is-active pool-kubelet idr-kubernetes-drain-resume")

with subtest("Rollback requeues a deferred budget that never became active"):
    before = selected("pool")
    east.succeed("touch /run/hold", "systemd-run --unit=hold-turn " + switch("sync"))
    east.wait_until_succeeds(f"""jq -e '.state.stage == "Opening"' {turn_file}""", timeout=90)
    west.succeed(switch("async"))
    west.wait_until_succeeds("idr-kubernetes-drain status | grep waiting", timeout=30)
    assert selected("pool") == before
    west.succeed("systemd-run --unit=supersede " + switch("failedHost"))
    west.wait_until_fails("test -e /var/lib/idr-kubernetes-drain/pool.queue", timeout=35)
    east.succeed("rm /run/hold")
    west.wait_until_succeeds("systemctl is-failed supersede", timeout=100)
    assert "west." in turn()
    west.succeed("systemctl reset-failed supersede ordinary", switch("async"))
    west.wait_until_succeeds("idr-kubernetes-drain status | grep pool | grep ready && "
                             f"test \"$({selection}pool)\" != {before}", timeout=90)
    previous = selected("pool")
    assert previous != before and not turn()
    east.succeed(ctl + "get node west.222222222222.mesh -o json | jq -e '.status.allocatable.pods == \"57\"'")

with subtest("A lost release reply must not skip a reverse budget turn to wait=false"):
    west.succeed("touch /run/hold", "systemd-run --unit=budget /run/booted-system/bin/switch-to-configuration test")
    west.wait_until_succeeds(f"""jq -e '.state.stage == "Opening"' {turn_file}""", timeout=60)
    west.succeed("test -e /run/idr-kubernetes-drain/hold-publishers")
    assert east.execute("idr-kubernetes-drain admit pool")[0] == 75
    # Recreate just the lost final reply by replaying the local journal
    # after the actual controller has finished its conditional release.
    west.succeed(f"cp {turn_file} /run/unconfirmed", "rm /run/hold")
    west.wait_until_succeeds("systemctl show budget -p ActiveState --value | grep -x inactive", timeout=55)
    assert not turn() and selected("pool") == before
    east.succeed(ctl + "get node west.222222222222.mesh -o json | jq -e '.status.allocatable.pods == \"42\"'")
    west.succeed(f"cp /run/unconfirmed {turn_file}", switch("async"))
    assert selected("pool") == previous and not turn()

with subtest("Restore a failed isolated sibling before reversing shared resources"):
    sibling_before = selected("sibling")
    west.fail(switch("failedSibling"))
    assert selected("sibling") != sibling_before and "other." in turn()
    assert selected("pool") == before and "west." not in turn()
    west.succeed(switch("async"))
    assert selected("sibling") == sibling_before and selected("pool") == previous
    assert not turn()
    west.succeed("systemctl is-active pool-kubelet", "systemctl is-active sibling-kubelet",
                 "test ! -e /run/idr-kubernetes-drain/hold-publishers")

with subtest("A worker ID conflict rejects a deployment before it retires the sibling"):
    sibling = "systemctl show sibling-kubelet -p InvocationID --value"
    before_sibling = west.succeed(sibling)
    put(west, "/run/proposed-ids", {"automatic": [], "ranges": [{"owner": "builds", "first": 524288, "count": 1048576}]})
    refused = west.fail(switch("removed") + " 2>&1")
    assert "cannot reserve IDs for worker pool" in refused, refused
    assert west.succeed(sibling) == before_sibling and not turn()
    assert not cordoned(workers[1][2])
    put(west, "/run/proposed-ids", {"automatic": [], "ranges": []})

with subtest("A shutdown drains the workers in one turn, and a deployment before their return goes ahead without them"):
    west_node = workers[2][2]
    # This fixture has no node lifecycle controller to drop the startup taint.
    east.succeed(ctl + f"""patch node {east_node} --type=merge -p '{{"spec":{{"taints":null}}}}'""")
    template["metadata"]["annotations"] = {"idr.io/disposable-empty-dir": "true"}
    apply(replica)
    rs = east.succeed(ctl + "get rs fixture -o jsonpath='{.metadata.uid}'").strip()
    owner = {"apiVersion": "apps/v1", "kind": "ReplicaSet", "name": "fixture", "uid": rs, "controller": True}
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "resident", "labels": labels, "ownerReferences": [owner],
                                                            "annotations": template["metadata"]["annotations"]},
           "spec": dict(spec, nodeName=west_node)})
    east.succeed(ctl + "wait --for=condition=Ready pod/resident --timeout=45s")
    west.succeed(f"rm -rf {saved} && mkdir {saved} && cp -a /run/fixture /run/pool-keys /run/sibling-keys {saved}/")
    # The drain comes before the machine stops its units.
    west.succeed("systemd-run --unit=collect -E PATH=/run/current-system/sw/bin /run/current-system/sw/bin/sh -c "
                 + shlex.quote(f"while sleep 2; do {collect}done"))
    # A second machine already has the turn. Wait for the shutdown itself
    # to ask for it before releasing it.
    occupying = begin(east, east_node)
    west.succeed("""jq -e '.workers[] | select(.name == "pool") |
                    .shutdownWaitSeconds == .timeoutSeconds and .shutdownWaitSeconds > 60' /etc/idr-kubernetes-drain.json""",
                 "systemctl poweroff --no-block")
    west.wait_until_succeeds("journalctl -u idr-kubernetes-drain-shutdown | grep 'Another worker holds'", timeout=25)
    east.succeed(ctl + "get pod resident")
    assert rpc(east, occupying, "Cancel")["tag"] == "Done"
    # A shared turn waits for the successor, which no controller creates here.
    # The Pod leaves before the machine stops.
    east.wait_until_fails(ctl + "get pod resident", timeout=60)
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "successor", "labels": labels, "ownerReferences": [owner],
                                                            "annotations": template["metadata"]["annotations"]},
           "spec": dict(spec, nodeName=east_node)})
    west.wait_for_shutdown()
    east.succeed(ctl + "delete pod successor --timeout=60s")
    # Other workers can take the turn while the machine is off.
    parked_turn = ctl + "get cm -n kube-system idr-worker-drain -o json | jq -r '.data[\"parked.west.222222222222.mesh\"]'"
    parked = east.succeed(parked_turn)
    assert "west." in parked and "other." in parked and "Sealed" in parked, parked
    assert not turn() and cordoned(west_node)
    assert rpc(east, ticket(east, east_node), "Probe")["tag"] == "Offer"
    east.succeed("journalctl -u controller | grep 'Parked the turn of stopped workers'")
    # Work that arrives meanwhile does not keep the workers from returning.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "arrival"}, "spec": dict(spec, nodeName=west_node)})
    west.start()
    west.wait_for_unit("multi-user.target")
    west.fail("systemctl is-active pool-kubelet")
    # While a start condition, such as a version check, holds a kubelet
    # back, the turn stays parked and a deployment goes ahead without it.
    west.succeed("touch /run/hold /run/hold-pool-kubelet", f"cp -a {saved}/. /run/")
    west.wait_until_succeeds("journalctl -u idr-kubernetes-drain-resume | grep 'return once their kubelets can start'", timeout=60)
    west.succeed(switch("async"), f"test -e {turn_file}", f"idr-kubernetes-drain check $(readlink -f {switch('retiring').split('/bin/')[0]}) boot")
    west.fail("systemctl is-active pool-kubelet")
    assert not turn() and "west." in east.succeed(parked_turn)

with subtest("A worker that never returns from a shutdown retires, and the others of its turn return"):
    retiring = workers[1][2]
    # Whoever held the kubelet back starts it, as the version check does. The
    # workers start, but do not get ready.
    west.succeed("rm /run/hold-pool-kubelet", "systemctl start pool-kubelet")
    west.wait_until_succeeds(f"""jq -e '.state.stage == "Opening"' {turn_file} && systemctl is-active pool-kubelet sibling-kubelet""", timeout=90)
    east.succeed(ctl + "wait --for=condition=Ready pod/arrival --timeout=60s", ctl + "delete pod arrival --timeout=60s")
    west.succeed("systemctl stop idr-kubernetes-drain-resume", "rm /run/hold", collect)
    assert "west." in turn() and "other." in turn()
    put(west, "/run/proposed-ids", {"automatic": [], "ranges": []})
    # Another cluster's Node can have the name of pool's worker, which is not retired.
    west.succeed(switch("removed"))
    west.succeed("test -e /var/lib/idr-kubernetes-drain/sibling.retired", f"test ! -e {turn_file}",
                 "test ! -e /var/lib/idr-kubernetes-drain/pool.retired", "systemctl is-active pool-kubelet")
    west.fail("systemctl cat sibling-kubelet")
    node = json.loads(east.succeed(ctl + f"get node {retiring} -o json"))
    assert node["spec"]["unschedulable"] and node["metadata"]["annotations"]["idr.io/retired"], node["metadata"]
    assert any(t["key"] == "idr.io/worker-maintenance" for t in node["spec"]["taints"]), node["spec"]
    assert not turn() and "parked." not in east.succeed(ctl + "get cm -n kube-system idr-worker-drain -o json")
    assert not cordoned(west_node)
    # A generation that has it again but no longer lists it keeps it closed.
    west.succeed(switch("async"), "systemctl start sibling-kubelet",
                 "idr-kubernetes-drain status | jq -se 'any(.worker == \"sibling\" and .retired)'")
    west.fail("systemctl is-active sibling-kubelet")
    # Once the registrar has retired it too, its runtime cannot start again.
    # The guard of its CNI still lets the service go.
    west.succeed("systemctl stop sibling-runtime", "systemctl is-active sibling-cni", switch("removed"))
    west.fail("systemctl cat sibling-cni")

def interrupt(stage, generation=None):
    # A turn that the cluster does not record.
    lone = dict(ticket(west, west_node), operation="unrecorded")
    generation = generation or west.succeed("readlink -f /run/current-system").strip()
    put(west, turn_file, {"version": 1, "state": {"parts": [{"ticket": lone, "prior": [["pool", selected("pool")]]}], "away": [],
                                                  "previous": generation, "target": generation,
                                                  "coupled": False, "reboot": False, "stage": stage}})


end_turns = "systemctl start idr-kubernetes-drain-forgotten"
abandoned = f"touch -d '1 hour ago' {turn_file}"

with subtest("Turns that nothing completes any more end by themselves"):
    # As after a restore of the cluster's store, the controller holds a turn
    # that west does not record, and west records one that the cluster does
    # not.
    begin(west, west_node)
    assert "west." in turn() and cordoned(west_node)
    interrupt("Draining")
    # A deployment's rollback can still complete a recent one.
    west.succeed(end_turns, f"test -e {turn_file}")
    west.succeed(abandoned, end_turns, f"test ! -e {turn_file}", "systemctl is-active pool-kubelet")
    assert "west." in turn()
    east.succeed("journalctl -u controller | grep 'that the cluster no longer records'")
    # The next run asks for the turn that west does not know.
    west.succeed(end_turns)
    assert not turn() and not cordoned(west_node)
    west.succeed("journalctl -u idr-kubernetes-drain-forgotten | grep 'no longer knew'")
    # As after a boot into a generation that the interrupted turn does not name.
    for stage in ("Draining", "Opening"):
        west.succeed("systemctl stop pool-kubelet")
        interrupt(stage, "/nix/store/other")
        west.succeed("rm -f /run/idr-kubernetes-drain/deployed", "systemctl restart idr-kubernetes-drain-resume")
        west.wait_until_succeeds(f"test ! -e {turn_file} && systemctl is-active pool-kubelet", timeout=90)

with subtest("A removed Node releases its turn"):
    begin(west, west_node)
    assert "west." in turn()
    # A queued change that failed after it had stopped the kubelet goes on.
    # Kubelet collects the sandboxes of deleted Pods only once a minute.
    west.succeed("export CONTAINER_RUNTIME_ENDPOINT=unix:///run/pool-runtime/containerd.sock; crictl pods -q | xargs -r crictl rmp -f")
    interrupt("Closed")
    west.succeed("systemctl stop pool-kubelet", abandoned, end_turns, f"test ! -e {turn_file}", "systemctl is-active pool-kubelet")
    west.succeed("systemctl stop pool-kubelet")
    east.succeed(ctl + f"delete node {west_node}")
    waiting = ticket(east, east_node)
    # The controller's periodic tick can release the turn before this Probe.
    assert rpc(east, waiting, "Probe")["tag"] in ("Busy", "Offer") and not turn()
    assert rpc(east, waiting, "Probe")["tag"] == "Offer"
    east.succeed("journalctl -u controller | grep 'Released the turn of removed Nodes'")

with subtest("A deployment retires its listed worker, and the next attempt replaces a lost confirmation"):
    unconfirmed = """jq -e '.state.stage == "Retiring"' /run/unconfirmed"""
    east.succeed("systemd-run --unit=record -E PATH=/run/current-system/sw/bin /run/current-system/sw/bin/sh -c "
                 + shlex.quote(f"until cp {turn_file} /run/unconfirmed && {unconfirmed}; do sleep 0.05; done"),
                 switch("retiring"), "test -e /var/lib/idr-kubernetes-drain/pool.retired")
    # As if the reply had not arrived.
    east.succeed(unconfirmed, "rm /var/lib/idr-kubernetes-drain/pool.retired", f"cp /run/unconfirmed {turn_file}")
    east.succeed("idr-kubernetes-drain recover", "test -e /var/lib/idr-kubernetes-drain/pool.retired", f"test ! -e {turn_file}")
    east.fail("systemctl is-active pool-kubelet")
    node = json.loads(east.succeed(ctl + f"get node {east_node} -o json"))
    assert node["spec"]["unschedulable"] and node["metadata"]["annotations"]["idr.io/retired"], node["metadata"]
    assert not turn()
