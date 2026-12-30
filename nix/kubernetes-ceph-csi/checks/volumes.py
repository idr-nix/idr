with subtest("Dynamically provision and mount both volumes"):
    for driver in drivers:
        create("PersistentVolumeClaim", driver, dict(
            storageClassName=driver, accessModes=["ReadWriteOnce"],
            resources=dict(requests=dict(storage="128Mi")),
        ))
    consume("east")
    mounts("east")
    for driver in drivers:
        api(f"exec east -- {box} sh -c 'echo {driver}-on-east > /{driver}/data && {box} sync'")
    api("delete pod east --wait --timeout=60s")
    wait(ctl + "get volumeattachments -o json | jq -e '.items == []'")
    wait("rbd device list --format json | jq -e '. == []'")
with subtest("A claim in the state declaration uses its own client for expansion"):
    claim = dict(apiVersion="v1", kind="PersistentVolumeClaim", metadata=dict(name="grow", namespace="apps"),
                 spec=dict(storageClassName="cephfs", accessModes=["ReadWriteMany"], resources=dict(requests=dict(storage="128Mi"))))
    run(f"echo {shlex.quote(json.dumps(claim))} | {ctl}create -f -")
    wait(ctl + "get pvc grow -n apps -o jsonpath='{.status.phase}' | grep -x Bound")
    grow = api("get pvc grow -n apps -o jsonpath='{.spec.volumeName}'")
    assert api(f"get pv {grow} -o jsonpath='{{.spec.csi.controllerExpandSecretRef.name}}'") == "expand"
    assert user("cephfs", "expand") == "expand-a"
restage = {name: [shlex.join(c) for c in commands] for name, commands in json.loads(run("cat /etc/restage.json")).items()}

volumes = {d: api(f"get pvc {d} -o jsonpath='{{.spec.volumeName}}'") for d in drivers}


def listed(name):
    # The volumes that the worker's drain would move, or None while unknown.
    results = [machine.execute(command) for command in restage[name]]
    assert all(status in (0, 75) for status, _ in results), results
    if any(status == 75 for status, _ in results):
        return None
    return sorted(" ".join(out for _, out in results).split())


def still_in_use(worker, slot):
    for driver in drivers:
        entity = f"{driver}-{slot}"
        code, reason = machine.execute(f"/etc/idr-ceph-csi/{worker}/csi-{driver} {entity} 2>&1")
        assert code == 75 and f"still uses {entity}" in reason, reason


with subtest("A rotation's publisher goes first, and the existing claims mount on another worker"):
    before = [revision(d) for d in drivers]
    run("/etc/publish-b")
    for driver, old in zip(drivers, before):
        assert revision(driver) != old and user(driver) == f"{driver}-b"
        # No volume is mounted, so nothing needs the previous client.
        run(f"ceph auth rm client.{driver}-a")
    assert user("cephfs", "expand") == "expand-b"
    run("ceph auth rm client.expand-a")
    api("""patch pvc grow -n apps --type=merge -p '{"spec":{"resources":{"requests":{"storage":"256Mi"}}}}'""")
    wait(ctl + "get pvc grow -n apps -o jsonpath='{.status.capacity.storage}' | grep -x 256Mi")
    consume("west")
    mounts("west")
    rotate("c")
    for driver in drivers:
        assert api(f"exec west -- {box} cat /{driver}/data") == f"{driver}-on-east"
    # Files that only their owner can read, for the isolated worker below.
    for driver in drivers:
        api(f"exec west -- {box} sh -c 'cd /{driver} && {box} chown 1001:1001 data && {box} chmod 600 data'")
with subtest("A worker lists the volumes of the previous client once Ceph accepts the new key, until they are unstaged"):
    assert listed("west") == []
    # The publisher goes first, with a key that Ceph does not have yet.
    generate("c")
    run("/etc/publish-c")
    assert listed("west") is None
    still_in_use("west", "b")
    # The collector learns of the volumes even while they cannot move.
    for driver in drivers:
        run(f"grep -Fx 'idr_csi_outdated_volumes{{volume=\"{volumes[driver]}\"}} 1' /run/idr-ceph-csi-west/csi-{driver}.prom")
    store("c")
    assert listed("west") == sorted(volumes.values())
    # A missing Secret does not mean the worker released its old key.
    api("delete secret client -n csi-rbd-keys --timeout=30s")
    assert listed("west") is None
    run(f"grep -Fx 'idr_csi_outdated_volumes{{volume=\"{volumes['rbd']}\"}} 1' /run/idr-ceph-csi-west/csi-rbd.prom")
    run("/etc/publish-c")
    assert listed("west") == sorted(volumes.values())
    api("delete pod west --wait --timeout=60s")
    retry(lambda _: listed("west") == [], timeout_seconds=60)
    # The publisher returns to b, which the isolated worker below starts with.
    run("/etc/publish-b")


runtime = f"/run/idr-kubernetes-runtime/{isolated}.json"
init = f"$(jq .init.pid {runtime})"
inner = f"nsenter --all --target {init} --setuid 0 --setgid 0 -- "


def isolate(name, claims=drivers, **spec):
    create("Pod", name, dict(
        nodeSelector={"kubernetes.io/hostname": node(isolated)}, hostUsers=False, automountServiceAccountToken=False,
        containers=[dict(
            name="consumer", image="local.test/probe:v1", imagePullPolicy="Never",
            volumeMounts=[dict(name=d, mountPath=f"/{d}") for d in claims],
        )],
        volumes=[dict(name=d, persistentVolumeClaim=dict(claimName=d)) for d in claims],
        terminationGracePeriodSeconds=1, **spec,
    ))


def ready(name):
    wait(ctl + f"get pod {name} -o json | jq -e '.status.containerStatuses[0].ready'")


def container(name):
    return api(f"get pod {name} -o jsonpath='{{.status.containerStatuses[0].containerID}}'")


def inside(name, script):
    return api(f"exec {name} -- {box} sh -c {shlex.quote(script)}")


def call(method, **request):
    # What root in the worker can send, with or without kubelet.
    body = shlex.quote(json.dumps(request))
    path = "/var/lib/kubelet/plugins/rbd.csi.ceph.com/csi.sock"
    return machine.execute(f"{inner} grpcurl -max-time 60 -plaintext -unix -import-path /etc -proto csi.proto -d {body} {path} csi.v1.Node/{method} 2>&1")[1]


def target(uid, name):
    return f"/var/lib/kubelet/pods/{uid}/volumes/kubernetes.io~csi/{name}/mount"


def assign(uid, name, slot):
    ids = json.dumps([dict(containerId=0, hostId=slot, length=65536)])
    run(inner + "sh -c " + shlex.quote(
        f"mkdir -p $(dirname {target(uid, name)}) && echo '{{\"uidMappings\":{ids},\"gidMappings\":{ids}}}' > /var/lib/kubelet/pods/{uid}/userns"))


def expose(slots):
    run(f"jq '.ids.slots.exposed = {slots}' {runtime} > {runtime}.next && mv {runtime}.next {runtime}")


with subtest("The host registers both drivers with a worker in its own user namespace"):
    # A newly enrolled kubelet refuses a nonempty root on its first start.
    wait(f"test -s {runtime}")
    run(inner + "test ! -e /var/lib/kubelet/plugins_registry")
    run(inner + "test ! -e /var/lib/kubelet/plugins")
    run(f"systemctl start --no-block {isolated}-kubelet")
    wait(ctl + f"get csinode {node(isolated)} -o json | jq -e '.spec.drivers | length == 2'")
    certify(isolated, f"{restricted}isolation=userNamespace")
with subtest("No container starts before its volumes are mapped to its Pod"):
    # Without exposed slots the host maps nothing. Kubelet still assigns one.
    expose(0)
    isolate("first", securityContext=dict(runAsUser=1001, runAsGroup=1001))
    wait(ctl + "get events -o json | jq -e '[.items[] | select(.involvedObject.name == \"first\" and .reason == \"Failed\" and (.message | contains(\"kubernetes.io~csi\")))] | length > 0'")
    assert run(f"grep -c idr-volume-pending /proc/{init}/mountinfo") == "2"
    assert run(inner + "find /var/lib/kubelet/pods -name data") == ""
    name = volumes["rbd"]
    handle = api(f"get pv {name} -o jsonpath='{{.spec.csi.volumeHandle}}'")
    stage = "/var/lib/kubelet/plugins/kubernetes.io/csi/rbd.csi.ceph.com/" + run(f"printf %s {handle} | sha256sum | cut -d' ' -f1") + "/globalmount"
    assert "still has the volume" in call("NodeUnstageVolume", volume_id=handle, staging_target_path=stage)
    expose(3)
    ready("first")
with subtest("Owner-only files keep their owner across both kinds of worker"):
    for driver in drivers:
        assert inside("first", f"{box} cat /{driver}/data") == f"{driver}-on-east"
        inside("first", f"echo isolated >> /{driver}/data")
        assert inside("first", f"{box} stat -c %u:%g:%a /{driver}/data") == "1001:1001:600"
    table = run("cat /proc/1/mountinfo")
    assert "kubernetes.io~csi" not in table and f"/run/{isolated}-csi-" not in table, table
with subtest("The worker's root gets no volume or slot of another Pod"):
    uid = api("get pod first -o jsonpath='{.metadata.uid}'")
    capability = dict(mount={}, access_mode=dict(mode=1))
    assert "Unexpected staging path" in call("NodeStageVolume", volume_id=handle, staging_target_path="/etc/globalmount", volume_capability=capability)
    assert "API server answered 403" in call("NodeStageVolume", volume_id="unknown", volume_capability=capability,
        staging_target_path=stage.replace(stage.split("/")[-2], run("printf unknown | sha256sum | cut -d' ' -f1")))
    assert "still has the volume" in call("NodeUnstageVolume", volume_id=handle, staging_target_path=stage)
    kubelet = run(inner + "pgrep -x kubelet")
    run(inner + f"kill -STOP {kubelet}")
    isolate("second", ["rbd"], nodeName=node(isolated))
    other = api("get pod second -o jsonpath='{.metadata.uid}'")
    held = int(run(inner + f"cat /var/lib/kubelet/pods/{uid}/userns | jq '.uidMappings[0].hostId'"))

    def publish(who="second"):
        return call("NodePublishVolume", volume_id=handle, staging_target_path=stage, target_path=target(other, name), volume_capability=capability,
            volume_context={"csi.storage.k8s.io/pod.name": who, "csi.storage.k8s.io/pod.namespace": "default"})

    assign(other, name, held)
    assert "The Pod is another one" in publish("first")
    assert "Another Pod still holds" in publish()
    for slot in [0, 65536 * 4, 65536 + 1]:
        assign(other, name, slot)
        assert "not one of the worker's slots" in publish()
    # The host must not read a file for the worker that the worker cannot.
    userns = f"/var/lib/kubelet/pods/{other}/userns"
    run(inner + f"ln -sf /etc/shadow {userns}")
    assert "Operation not permitted" in publish()
    run(inner + f"rm {userns}")
    assign(other, name, next(65536 * n for n in [1, 2, 3] if 65536 * n != held))
    assert publish().strip() == "{}"
    assert run(f"grep -c '{other}.*idmapped' /proc/{init}/mountinfo") == "1"
    assert call("NodeUnpublishVolume", volume_id=handle, target_path=target(other, name)).strip() == "{}"
    run(inner + f"rm -r /var/lib/kubelet/pods/{other}")
    run(inner + f"kill -CONT {kubelet}")
    api("delete pod second --timeout=60s")
with subtest("A rotation leaves the mounted volumes with their client"):
    rotate("a")
    run("/etc/publish-c")
    for driver in drivers:
        assert user(driver) == f"{driver}-c"
with subtest("A running Pod keeps its volumes while the host services restart"):
    before = container("first")
    services = " ".join(f"{isolated}-csi-{d}" for d in drivers)
    run(f"systemctl restart {services} " + " ".join(f"{isolated}-csi-{d}-driver" for d in drivers))
    reports = {d: f"/run/{isolated}-csi-{d}/metrics.prom" for d in drivers}
    outdated = {d: f"idr_csi_outdated_volumes{{volume=\"{volumes[d]}\"}} 1" for d in drivers}
    for driver in drivers:
        inside("first", f"echo restarted >> /{driver}/data")
        # The services read the Secrets at once and find the replaced key.
        wait(f"grep -Fx '{outdated[driver]}' {reports[driver]}")
    # The first report after a start already shows what was read before.
    run(f"systemctl stop {services} && rm {' '.join(reports.values())} && systemctl start {services}")
    for driver in drivers:
        wait(f"test -e {reports[driver]}")
        assert outdated[driver] in run(f"cat {reports[driver]}").splitlines()
        wait(f"journalctl -u {isolated}-csi-{driver} | grep -F 'PersistentVolume {volumes[driver]} is mounted with a CephX key that its Secret no longer holds. Pods on the worker that use it: default/first'")
    assert listed(isolated) == sorted(volumes.values())
    still_in_use(isolated, "b")
    assert container("first") == before
with subtest("Volumes return after the worker's namespaces and kubelet's state are lost"):
    run(f"systemctl stop {isolated}-kubelet && kill -KILL {init}")
    run(f"systemctl stop {isolated}-namespaces")
    run(f"rm -r --one-file-system /var/lib/idr-kubelet/{isolated}-kubelet/root/*")
    run(f"systemctl start --no-block {isolated}-kubelet")
    wait(ctl + f"get pod first -o json | jq -e '.status.containerStatuses[0] | .ready and .containerID != \"{before}\"'")
    for driver in drivers:
        assert inside("first", f"{box} cat /{driver}/data").splitlines() == [f"{driver}-on-east", "isolated", "restarted"]
with subtest("After a leak, one rotation replaces every key in any order, and mounted volumes keep working"):
    # The publisher goes first and switches to a, whose new key Ceph does not
    # have yet. The mounts use b.
    for slot in "abc":
        generate(slot)
    run("apply-storage")
    # The services check at once after a start, and otherwise every minute.
    # A driver that accepts a connection and never answers it must
    # report a failed probe even while there are no new mounts.
    run(f"systemctl kill -s STOP {isolated}-csi-rbd-driver")
    try:
        run(f"systemctl restart {services}")
        for driver in drivers:
            assert user(driver) == f"{driver}-a"
            wait(f"journalctl -u {isolated}-csi-{driver} | grep -F 'Ceph has not accepted the new CephX key in the Secret csi-{driver}-keys/client'")
            wait(f"grep -F 'idr_csi_operations_total{{operation=\"VerifyKey\",result=\"Failed\"}}' {reports[driver]}")
        wait(f"grep -F 'idr_csi_operations_total{{operation=\"DriverProbe\",result=\"Unavailable\"}}' {reports['rbd']}")
    finally:
        run(f"systemctl kill -s CONT {isolated}-csi-rbd-driver")
    assert listed(isolated) is None
    for slot in "abc":
        store(slot)
    for driver in drivers:
        inside("first", f"echo leaked >> /{driver}/data && {box} sync")
    wait(f"grep -F 'idr_csi_operations_total{{operation=\"DriverProbe\",result=\"ok\"}}' {reports['rbd']}")
    retry(lambda _: listed(isolated) == sorted(volumes.values()), timeout_seconds=90)
drained = [shlex.join(command) for command in json.loads(run("cat /etc/csi-drained.json"))]
with subtest("Volumes take the new key once their Pod has left the worker"):
    api("delete pod first --timeout=60s")
    for command in drained:
        wait(command)
    assert listed(isolated) == []
    isolate("first", securityContext=dict(runAsUser=1001, runAsGroup=1001))
    ready("first")
    for driver in drivers:
        assert inside("first", f"{box} cat /{driver}/data").splitlines() == [f"{driver}-on-east", "isolated", "restarted", "leaked"]
        run(f"/etc/idr-ceph-csi/{isolated}/csi-{driver} {driver}-b {driver}-c")
        metrics = f"/run/{isolated}-csi-{driver}/metrics.prom"
        wait(f"grep -qx 'idr_csi_volumes{{state=\"staged\"}} 1' {metrics} && ! grep -q '^idr_csi_outdated_volumes' {metrics}")
with subtest("Nothing stays mapped on the host"):
    assert [machine.execute(command)[0] for command in drained] == [1, 1]
    api("delete pod first --timeout=60s")
    wait(ctl + "get volumeattachments -o json | jq -e '.items == []'")
    wait("rbd device list --format json | jq -e '. == []'")
    for command in drained:
        run(command)

with subtest("The host plugin closes and reopens an encrypted RBD device for an isolated Pod"):
    source = json.loads(api("get storageclass rbd -o json"))
    encrypted = dict(apiVersion="storage.k8s.io/v1", kind="StorageClass", metadata=dict(name="encrypted"),
                     provisioner=source["provisioner"], parameters=dict(source["parameters"], encrypted="true"),
                     reclaimPolicy="Delete")
    run("openssl rand -hex 32 | jq -R '{stringData: {encryptionPassphrase:.}}' | "
        + ctl + "patch secret client -n csi-rbd-keys --type=merge --patch-file=/dev/stdin")
    run(f"echo {shlex.quote(json.dumps(encrypted))} | {ctl}create -f -")
    create("PersistentVolumeClaim", "encrypted", dict(storageClassName="encrypted", accessModes=["ReadWriteOnce"],
                                                      resources=dict(requests=dict(storage="512Mi"))))
    for name in ["write", "read"]:
        isolate(name, claims=["encrypted"])
        ready(name)
        assert run("lsblk -nr -o FSTYPE | grep -cx crypto_LUKS") == "1"
        if name == "write":
            inside(name, f"echo preserved > /encrypted/data && {box} sync")
        else:
            assert inside(name, f"{box} cat /encrypted/data") == "preserved"
        api(f"delete pod {name} --timeout=60s")
        wait("rbd device list --format json | jq -e '. == []'")
    api("delete pvc encrypted --timeout=60s")

with subtest("Deleting the claims reclaims their dynamically provisioned volumes"):
    for driver, volume in volumes.items():
        assert api(f"get pv {volume} -o jsonpath='{{.spec.persistentVolumeReclaimPolicy}}'") == "Delete"
        api(f"delete pvc {driver} --timeout=60s")
        wait(f'remaining=$({ctl}get pv {volume} --ignore-not-found -o name) && test -z "$remaining"')
    # The expansion claim is the one subvolume that should survive.
    kept = api("get pvc grow -n apps -o jsonpath='{.spec.volumeName}'")
    subvolume = api(f"get pv {kept} -o jsonpath='{{.spec.csi.volumeAttributes.subvolumeName}}'")
    assert subvolume
    wait("rbd ls -p rbd --format json | jq -e '. == []'")
    wait(f"""ceph fs subvolume ls shared csi --format=json | jq -e --arg kept {shlex.quote(subvolume)} 'map(.name) == [$kept]'""")
