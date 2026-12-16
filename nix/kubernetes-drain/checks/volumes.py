# Drive the authenticated RPC one step at a time so a missing observation
# cannot pass by timing. The API and eviction are real. This fixture supplies
# the CSI registration, binding and kubelet reports, without a storage backend.
with subtest("A PVC move waits for the same binding and a reported mount"):
    source, target = workers[0][2], workers[2][2]
    driver = "fixture.csi.test"
    storage_api = "storage.k8s.io/v1"
    apply({"apiVersion": storage_api, "kind": "StorageClass", "metadata": {"name": "portable"},
           "provisioner": driver})
    apply({"apiVersion": storage_api, "kind": "CSIDriver", "metadata": {"name": driver},
           "spec": {"attachRequired": True, "volumeLifecycleModes": ["Persistent"]}})

    def patch_volume(resource, body, status=False):
        subresource = " --subresource=status" if status else ""
        east.succeed(ctl + f"patch {resource}{subresource} --type=merge -p " + shlex.quote(json.dumps(body)))

    def volume_uid(resource):
        return east.succeed(ctl + f"get {resource} -o jsonpath='{{.metadata.uid}}'").strip()

    volume_spec = {"storageClassName": "portable", "accessModes": ["ReadWriteOnce"], "volumeMode": "Filesystem"}
    for claim in ("data", "other", "disk"):
        claim_spec = dict(volume_spec, volumeMode="Block") if claim == "disk" else volume_spec
        apply({"apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {"name": claim},
               "spec": dict(claim_spec, volumeName=claim, resources={"requests": {"storage": "1Gi"}})})
        apply({"apiVersion": "v1", "kind": "PersistentVolume", "metadata": {"name": claim},
               "spec": dict(claim_spec, capacity={"storage": "1Gi"},
                            csi={"driver": driver, "volumeHandle": "storage-id-" + claim},
                            claimRef={"name": claim, "namespace": "default", "uid": volume_uid("pvc/" + claim)})})
        patch_volume("pv/" + claim, {"status": {"phase": "Bound"}}, True)
        # Kubernetes keeps this condition on every bound claim.
        patch_volume("pvc/" + claim, {"status": {"phase": "Bound", "capacity": {"storage": "1Gi"},
                                                "accessModes": ["ReadWriteOnce"],
                                                "conditions": [{"type": "Unused", "status": "False"}]}}, True)

    def attach(node, claim="data"):
        apply({"apiVersion": storage_api, "kind": "VolumeAttachment", "metadata": {"name": claim},
               "spec": {"attacher": driver, "nodeName": node, "source": {"persistentVolumeName": claim}}})
        patch_volume("volumeattachment/" + claim, {"status": {"attached": True}}, True)

    attach(source)
    claim_uid = volume_uid("pvc/data")
    volume_labels = {"app": "volume", "release": "one"}
    volume_mount = {"name": "data", "mountPath": "/data"}
    prepare = {"name": "prepare", "image": "local.test/probe:v1", "resources": {"limits": {"cpu": "50m"}}}
    # The API server merges the Pod's own labels into the selector of its spread.
    spread = {"maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "ScheduleAnyway",
              "labelSelector": {"matchLabels": {"app": "volume"}}, "matchLabelKeys": ["release"]}
    volume_pod = {"terminationGracePeriodSeconds": 0, "topologySpreadConstraints": [spread],
                  "initContainers": [dict(prepare, volumeMounts=[dict(volume_mount, subPath="original")])],
                  "containers": [{"name": "work", "image": "local.test/probe:v1",
                                  "resources": {"limits": {"cpu": "100m"}},
                                  "volumeMounts": [dict(volume_mount, subPath="original")]}],
                  "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "data"}}]}
    volume_specification = {"replicas": 1, "selector": {"matchLabels": volume_labels},
                            "template": {"metadata": {"labels": volume_labels}, "spec": volume_pod}}
    apply({"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "volume"}, "spec": volume_specification})
    parent = {"apiVersion": "apps/v1", "kind": "Deployment", "name": "volume",
              "uid": volume_uid("deploy/volume"), "controller": True}
    apply({"apiVersion": "apps/v1", "kind": "ReplicaSet", "metadata": {"name": "volume", "ownerReferences": [parent]},
           "spec": volume_specification})
    volume_owner = {"apiVersion": "apps/v1", "kind": "ReplicaSet", "name": "volume",
                    "uid": volume_uid("rs/volume"), "controller": True}
    volume_status = {"name": "work", "ready": True, "state": {"running": {}}, "image": "local.test/probe:v1",
                     "imageID": "fixture", "restartCount": 0}

    def volume_replica(name, node, mounted, **changes):
        apply({"apiVersion": "v1", "kind": "Pod", "spec": dict(volume_pod, nodeName=node, **changes),
               "metadata": {"name": name, "labels": volume_labels, "ownerReferences": [volume_owner]}})
        mount = changes.get("containers", volume_pod["containers"])[0]["volumeMounts"][0]
        report = {"name": mount["name"], "mountPath": mount["mountPath"]}
        container = dict(volume_status, volumeMounts=[report] if mounted else [])
        patch_volume(f"pod/{name}", {"status": {"phase": "Running", "containerStatuses": [container],
                                               "conditions": [{"type": "Ready", "status": "True"}]}}, True)

    ticket = {"bindings": [json.loads(east.succeed(f"cat {pki}/{source}"))], "operation": "volume", "revision": ""}
    rpc_path = "/var/lib/idr-kubernetes-drain/pool."

    def volume_rpc(action, expected, joint=None):
        # The paused kubelets cannot renew their own leases during the simulated handover.
        now = east.succeed("date -u +%Y-%m-%dT%H:%M:%S.%6NZ").strip()
        for node in ([source, target, workers[1][2]] if joint else [source, target]):
            patch_volume(f"lease/{node} -n kube-node-lease", {"spec": {"renewTime": now}})
        req = {"ticket": joint or ticket, "action": action, "claims": {}}
        client, names = (west, ["pool", "sibling"]) if joint else (east, ["pool"])
        put(client, rpc_path + "request", {"version": 1, "state": [action, names, req]})
        client.succeed("systemctl start pool-drain-rpc")
        key, reply = json.loads(client.succeed("cat " + rpc_path + "reply"))["state"]
        assert key == action and reply["tag"] in expected.split(), reply
        return reply.get("contents")

    # Keep the real kubelets from racing the fixture's status writes.
    for machine in (east, west):
        machine.succeed("systemctl freeze pool-kubelet")
    east.succeed(ctl + f"""patch node {target} --type=merge -p '{{"spec":{{"taints":null}}}}'""")
    ticket["revision"] = volume_rpc("Probe", "Offer")
    volume_replica("source", source, True)
    assert "eligible" in volume_rpc("Begin", "Refused")
    assert not turn()
    registration = {"name": driver, "nodeID": target, "allocatable": {"count": 1}}
    patch_volume(f"csinode/{target}", {"spec": {"drivers": [registration]}})
    east.succeed(ctl + "delete pod/source")
    volume_replica("source", source, True, nodeSelector={"kubernetes.io/hostname": source})
    volume_rpc("Begin", "Refused")
    east.succeed(ctl + "delete pod/source")
    expression = dict(volume_pod["containers"][0], volumeMounts=[dict(volume_mount, subPathExpr="$(POD_UID)")])
    volume_replica("source", source, True, containers=[expression])
    assert "subPathExpr" in volume_rpc("Begin", "Refused")
    east.succeed(ctl + "delete pod/source")
    volume_replica("source", source, True)
    slots = east.succeed(ctl + f"get node {target} -o jsonpath='{{.status.allocatable.pods}}'").strip()
    patch_volume(f"node/{target}", {"status": {"allocatable": {"pods": "0"}}}, True)
    volume_rpc("Begin", "Refused")
    patch_volume(f"node/{target}", {"status": {"allocatable": {"pods": slots}}}, True)
    # A bound claim on a scheduled Pod already consumes the last slot, even before attach.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "reserved"},
           "spec": dict(volume_pod, nodeName=target,
                        volumes=[{"name": "data", "persistentVolumeClaim": {"claimName": "other"}}])})
    assert "eligible" in volume_rpc("Begin", "Refused")
    east.succeed(ctl + "delete pod/reserved")
    # Check the admitted defaults on the unchanged source before varying only the live template.
    east.succeed(ctl + """get pod/source -o json | jq -e '
        .spec.containers[0].resources.requests.cpu == "100m" and
        any(.spec.volumes[]; .projected != null)'""")
    work = volume_pod["containers"][0]
    larger = dict(work, resources={"requests": {"cpu": "4"}})
    sidecar = {"name": "extra", "image": work["image"], "resources": {"requests": {"cpu": "10m"}}}
    scratch = {"name": "scratch", "ephemeral": {"volumeClaimTemplate": {"spec": dict(
        volume_spec, resources={"requests": {"storage": "1Gi"}})}}}
    for change in ({"containers": [larger]}, {"containers": [work, sidecar]},
                   {"volumes": volume_pod["volumes"] + [scratch]}):
        patch_volume("rs/volume", {"spec": {"template": {"spec": dict(volume_pod, **change)}}})
        volume_rpc("Begin", "Refused")
        assert not turn()
    patch_volume("rs/volume", {"spec": {"template": {"spec": volume_pod}}})
    # The destination's room counts init containers, as the scheduler does.
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "prepared"},
           "spec": {"nodeName": target, "terminationGracePeriodSeconds": 0, "initContainers": [prepare], "containers": [{"name": "work", "image": work["image"]}]}})
    volume_rpc("Begin", "Held")
    apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "volume"},
           "spec": {"minAvailable": 1, "selector": {"matchLabels": volume_labels}}})
    assert "disruption budget" in volume_rpc("Step", "Waiting")
    east.succeed(ctl + "get pod source", ctl + "delete pdb volume")
    volume_rpc("Step", "Held")
    east.fail(ctl + "get pod source")
    pending = turn()
    assert claim_uid in pending and "storage-id" not in pending
    east.succeed(ctl + "delete volumeattachment/data")
    attach(target)
    # The template and Ready replica agree with each other on each changed mapping.
    for change in ({"subPath": "different"}, {"mountPath": "/cache"}):
        original = volume_pod["containers"][0]
        changed = dict(original, volumeMounts=[{**volume_mount, "subPath": "original", **change}])
        patch_volume("rs/volume", {"spec": {"template": {"spec": {"containers": [changed]}}}})
        volume_replica("wrong", target, True, containers=[changed])
        volume_rpc("Step", "Waiting")
        assert turn() == pending
        east.succeed(ctl + "delete pod/wrong")
    patch_volume("rs/volume", {"spec": {"template": {"spec": {"containers": volume_pod["containers"]}}}})
    # A new ReplicaSet under another Deployment of the same name cannot
    # confirm this move, even with the right mount.
    apply({"apiVersion": "apps/v1", "kind": "ReplicaSet", "spec": volume_specification,
           "metadata": {"name": "revision", "ownerReferences": [dict(parent, uid="another")]}})
    volume_owner = dict(volume_owner, name="revision", uid=volume_uid("rs/revision"))
    volume_replica("target", target, True)
    volume_rpc("Step", "Waiting")
    assert turn() == pending
    patch_volume("pod/target", {"status": {"containerStatuses": [dict(volume_status, volumeMounts=[])]}}, True)
    patch_volume("rs/revision", {"metadata": {"ownerReferences": [parent]}})
    volume_rpc("Step", "Waiting")
    assert turn() == pending
    patch_volume("pod/target", {"status": {"containerStatuses": [dict(volume_status, volumeMounts=[volume_mount])]}}, True)
    patch_volume("pv/data", {"spec": {"claimRef": {"uid": "wrong"}}})
    volume_rpc("Step", "Fault Waiting")
    assert turn() == pending
    patch_volume("pv/data", {"spec": {"claimRef": {"uid": claim_uid}}})
    volume_rpc("Step", "Held")
    volume_rpc("Step", "Empty")
    volume_rpc("Cancel", "Done")
    assert not turn()

with subtest("A worker moves only the Pods of the volumes that it has to stage again"):
    # The volume's Pod moves back to the source. The worker's check stands in
    # for the storage driver, and a loop for the paused kubelets' leases.
    east.succeed(ctl + f"""patch node {source} --type=merge -p '{{"spec":{{"taints":null}}}}'""")
    patch_volume(f"csinode/{source}", {"spec": {"drivers": [dict(registration, nodeID=source)]}})
    renewal = "; ".join(ctl + f"patch lease {node} -n kube-node-lease --type=merge -p "
                        + '"{\\"spec\\":{\\"renewTime\\":\\"$now\\"}}"' for node in (source, target))
    renew = f"while true; do now=$(date -u +%Y-%m-%dT%H:%M:%S.%6NZ); {renewal}; sleep 2; done"
    east.succeed("systemd-run --unit=renew-leases -p Environment=PATH=/run/current-system/sw/bin bash -c " + shlex.quote(renew))
    # While its budget blocks the eviction, the worker does not take the turn.
    apply({"apiVersion": "policy/v1", "kind": "PodDisruptionBudget", "metadata": {"name": "volume"},
           "spec": {"minAvailable": 1, "selector": {"matchLabels": volume_labels}}})
    west.succeed("echo data > /run/restage-pool", "systemctl start --no-block pool-restage")
    west.wait_until_succeeds("journalctl -u pool-restage | grep -q 'does not allow its eviction'", timeout=30)
    assert not turn()
    east.succeed(ctl + "delete pdb volume")
    east.wait_until_fails(ctl + "get pod target", timeout=60)
    assert '"volumes":["data"]' in turn()
    # The standalone Pod would refuse a drain of the whole worker.
    east.succeed(ctl + "get pod prepared", ctl + f"get node {target} -o jsonpath='{{.spec.unschedulable}}' | grep -x true")
    east.succeed(ctl + "delete volumeattachment/data")
    attach(source)
    volume_replica("back", source, True)
    west.wait_until_succeeds("journalctl -u pool-restage | grep -q 'unstage the volumes'", timeout=60)
    assert turn()
    west.succeed("rm /run/restage-pool")
    west.wait_until_succeeds("systemctl show pool-restage -p ActiveState --value | grep -x inactive", timeout=30)
    assert west.succeed("systemctl show pool-restage -p Result --value").strip() == "success"
    assert not turn()
    east.succeed(ctl + f"get node {target} -o json | jq -e '.spec.unschedulable != true'", ctl + "get pod prepared")
    west.succeed("""grep -F 'result="restaged"' /var/lib/idr-kubernetes-drain/pool.prom""")
    east.wait_until_succeeds("""grep -Fx 'idr_kubernetes_drain_turns_total{result="restaged"} 1.0' /run/controller/metrics.prom""", timeout=60)
    # Most requests of a turn reuse the worker's accepted registration.
    exported = [line.rsplit(" ", 1) for line in east.succeed("cat /run/controller/metrics.prom").splitlines()]
    requests, reads = (sum(float(value) for sample, value in exported if sample.startswith(f"idr_kubernetes_drain_{metric}_total"))
                       for metric in ("worker_requests", "binding_reads"))
    print(f"The controller read a registration {reads} times for {requests} requests")
    assert 0 < reads < requests
    assert any(sample == "idr_kubernetes_drain_cpu_seconds_total" and float(value) > 0 for sample, value in exported)

with subtest("A refused volume leaves the others free to move"):
    apply({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "blocked"},
           "spec": dict(volume_pod, nodeName=source,
                        volumes=[{"name": "data", "persistentVolumeClaim": {"claimName": "other"}}])})
    blocked_uid = volume_uid("pod/blocked")
    east.succeed("printf 'other\\ndata\\n' > /run/restage-pool", "systemctl start --no-block pool-restage")
    east.wait_until_fails(ctl + "get pod back", timeout=45)
    assert '"volumes":["data"]' in turn() and volume_uid("pod/blocked") == blocked_uid
    east.succeed(ctl + "delete volumeattachment/data")
    attach(target)
    volume_replica("returned", target, True)
    east.wait_until_succeeds("journalctl -u pool-restage | grep -q 'unstage the volumes'", timeout=45)
    east.succeed("echo other > /run/restage-pool")
    east.wait_until_succeeds("systemctl is-failed pool-restage", timeout=30)
    east.succeed("journalctl -u pool-restage | grep 'Cannot stage other again'",
                 "systemctl reset-failed pool-restage", "rm /run/restage-pool",
                 ctl + f"get node {source} -o json | jq -e '.spec.unschedulable != true'")
    assert not turn() and volume_uid("pod/blocked") == blocked_uid
    east.succeed("systemctl stop renew-leases")
    east.succeed(ctl + "delete pod/returned pod/blocked pod/prepared rs/volume rs/revision deploy/volume volumeattachment/data --wait=false")

with subtest("A raw block move waits for the same StatefulSet member on the new attachment"):
    prefix = "idr.io.node-restriction.kubernetes.io/"
    disk_labels = {"app": "disk"}
    block = {"terminationGracePeriodSeconds": 0, "nodeSelector": {prefix + "isolation": "host", prefix + "raw-rbd": "v1"},
             "containers": [{"name": "work", "image": work["image"], "volumeDevices": [{"name": "disk", "devicePath": "/dev/disk"}]}],
             "volumes": [{"name": "disk", "persistentVolumeClaim": {"claimName": "disk"}}]}
    apply({"apiVersion": "apps/v1", "kind": "StatefulSet", "metadata": {"name": "disk"},
           "spec": {"serviceName": "disk", "replicas": 2, "selector": {"matchLabels": disk_labels},
                    "template": {"metadata": {"labels": disk_labels}, "spec": block}}})
    disk_owner = {"apiVersion": "apps/v1", "kind": "StatefulSet", "name": "disk",
                  "uid": volume_uid("sts/disk"), "controller": True}

    def member(name, node):
        apply({"apiVersion": "v1", "kind": "Pod", "spec": dict(block, nodeName=node),
               "metadata": {"name": name, "labels": disk_labels, "ownerReferences": [disk_owner]}})
        patch_volume("pod/" + name, {"status": {"phase": "Running", "containerStatuses": [volume_status],
                                               "conditions": [{"type": "Ready", "status": "True"}]}}, True)

    for node in (source, target):
        patch_volume("node/" + node, {"metadata": {"labels": block["nodeSelector"]}})
    attach(source, "disk")
    member("disk-0", source)
    ticket["revision"] = volume_rpc("Probe", "Offer")
    volume_rpc("Begin", "Held")
    volume_rpc("Step", "Held")
    east.fail(ctl + "get pod disk-0")
    east.succeed(ctl + "delete volumeattachment/disk")
    attach(target, "disk")
    member("disk-1", target)
    volume_rpc("Step", "Waiting")
    east.succeed(ctl + "delete pod disk-1")
    member("disk-0", target)
    volume_rpc("Step", "Held")
    volume_rpc("Step", "Empty")
    volume_rpc("Cancel", "Done")
    east.succeed(ctl + "delete pod/disk-0 sts/disk volumeattachment/disk --wait=false")
    for node in (source, target):
        patch_volume("node/" + node, {"metadata": {"labels": {key: None for key in block["nodeSelector"]}}})
        patch_volume(f"csinode/{node}", {"spec": {"drivers": []}})

with subtest("Two workers on one machine cannot both reserve the last CSI slot elsewhere"):
    sibling = workers[1][2]
    west.succeed("systemctl freeze sibling-kubelet")
    for node, host in [(source, "a"), (target, "b"), (sibling, "b")]:
        patch_volume("node/" + node, {"metadata": {"labels": {prefix + "host": host}}, "spec": {"taints": None}})
    for claim, placement in (("data", target), ("other", sibling)):
        attach(placement, claim)
        volume_labels = {"app": claim}
        volumes = [{"name": "data", "persistentVolumeClaim": {"claimName": claim}}]
        desired = {"replicas": 1, "selector": {"matchLabels": volume_labels},
                   "template": {"metadata": {"labels": volume_labels}, "spec": dict(volume_pod, volumes=volumes)}}
        apply({"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": claim}, "spec": desired})
        parent = dict(parent, name=claim, uid=volume_uid("deploy/" + claim))
        apply({"apiVersion": "apps/v1", "kind": "ReplicaSet", "metadata": {"name": claim, "ownerReferences": [parent]}, "spec": desired})
        volume_owner = dict(volume_owner, name=claim, uid=volume_uid("rs/" + claim))
        volume_replica(claim, placement, True, volumes=volumes)
    joint_ticket = {"bindings": [json.loads(west.succeed(f"cat {pki}/{node}")) for node in (target, sibling)],
              "operation": "shared", "revision": ""}
    joint_ticket["revision"] = volume_rpc("Probe", "Offer", joint_ticket)
    for slots in (1, 2):
        registration = {"name": driver, "nodeID": source, "allocatable": {"count": slots}}
        patch_volume(f"csinode/{source}", {"spec": {"drivers": [registration]}})
        if slots == 1:
            assert "eligible" in volume_rpc("Begin", "Refused", joint_ticket)
            assert not turn()
        else:
            volume_rpc("Begin", "Held", joint_ticket)
            assert target in turn() and sibling in turn()
            volume_rpc("Cancel", "Done", joint_ticket)
    for claim in ("data", "other"):
        east.succeed(ctl + f"delete pod/{claim} rs/{claim} deploy/{claim} volumeattachment/{claim} --wait=false")
    patch_volume(f"csinode/{source}", {"spec": {"drivers": []}})
    west.succeed("systemctl thaw sibling-kubelet")
    for machine in (east, west):
        machine.succeed("systemctl thaw pool-kubelet")
