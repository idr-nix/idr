devices = "/var/lib/kubelet/plugins/kubernetes.io/csi/volumeDevices"
helper = {name: json.loads(run(f"cat /etc/raw-block-{name}.json")) for name in workers}
settings = {name: json.loads(run(f"cat {helper[name][2]}")) for name in workers}


def claim(name, mode="ReadWriteOnce"):
    create("PersistentVolumeClaim", name, dict(
        storageClassName="rbd", volumeMode="Block", accessModes=[mode],
        resources=dict(requests=dict(storage="64Mi")),
    ))


def writer(volume, **spec):
    return dict(
        hostNetwork=True, terminationGracePeriodSeconds=1,
        containers=[dict(
            name="c", image="local.test/probe:v1", imagePullPolicy="Never",
            volumeDevices=[dict(name="d", devicePath="/dev/xvda")],
        )],
        volumes=[dict(name="d", persistentVolumeClaim=dict(claimName=volume))],
    ) | spec


def start(pod, worker, volume):
    create("Pod", pod, writer(volume, nodeName=node(worker)))


def ready(pod):
    api(f"wait pod/{pod} --for=condition=Ready --timeout=90s")


def content(pod):
    return api(f"exec {pod} -- {box} dd if=/dev/xvda bs=10 count=1 status=none")


def holds(pods):
    """Each Pod's volume has one loop device that kubelet can recognise, and nothing else has any."""
    uids = sorted(api(f"get pod {pod} -o jsonpath='{{.metadata.uid}}'") for pod in pods)
    listing = "for f in /sys/block/loop*/loop/backing_file; do test ! -e $f || sed 's|.*/||' $f; done | sort | tr '\\n' ' '"
    wait(f"test \"$({listing})\" = '{''.join(uid + ' ' for uid in uids)}'")


def mapped(count):
    wait(f"rbd device list --format json | jq -e 'length == {count}'")


def capable(worker):
    return machine.execute(" ".join(helper[worker]) + " 2>&1")


def released(worker):
    command = f"{helper[worker][0]} released {helper[worker][2]}"
    return machine.execute(f"systemd-run --quiet --wait --pipe --collect -p PrivateDevices=yes {command}")[0] == 0


def restarted(worker):
    wait(ctl + f"get --raw /api/v1/nodes/{node(worker)}/proxy/healthz")


def outdated(worker, manual=()):
    """Only volumes that may move go to the drain. The collector learns of all of them."""
    names = " ".join(run(shlex.join(command)) for command in json.loads(run("cat /etc/restage.json"))[worker]).split()
    reported = run(f"grep -v '^#' /run/idr-ceph-csi-{worker}/csi-rbd.prom || true").splitlines()
    assert sorted(reported) == sorted(f'idr_csi_outdated_volumes{{volume="{name}"}} 1' for name in [*names, *manual])
    return sorted(names)


def within_kubelet(command):
    return run(f"nsenter -t {pid('east-kubelet')} -m -- {command}")


def losetup(arguments):
    """A request from kubelet's own cgroup and mounts, which must fail."""
    script = f"echo $$ > /sys/fs/cgroup{settings['east']['cgroup']}/cgroup.procs; exec nsenter -t {pid('east-kubelet')} -m -- {settings['east']['losetup']} {arguments} 2>&1"
    status, output = machine.execute(f"sh -c {shlex.quote(script)}")
    assert status == 1, output
    return output


with subtest("Only the worker that enables raw block volumes runs them"):
    claim("a")
    claim("b")
    start("denied", "west", "b")
    start("a", "east", "a")
    ready("a")
    assert capable("east") == (0, "v1\n")
    assert capable("west")[0] == 1
    wait(ctl + "get events --field-selector involvedObject.name=denied | grep losetup")
    for device in ["loop-control", "loop0"]:
        run(f"sh -c ': < /dev/{device}'")
        for worker in workers:
            output = machine.fail(f"systemd-run --wait --pipe --slice=system-{worker}.slice sh -c ': < /dev/{device}' 2>&1")
            assert "Operation not permitted" in output, output
    api("delete pod denied --timeout=60s")
    mapped(1)
    holds(["a"])
    api(f"exec a -- {box} sh -c '{box} echo from-east | {box} dd of=/dev/xvda conv=sync,fsync status=none'")
with subtest("The helper refuses other callers, images and loop devices"):
    device, live = run("losetup -nO NAME,BACK-FILE").split()
    for worker in workers:
        output = machine.fail(f"systemd-run --wait --pipe --slice=system-{worker}.slice {settings['east']['losetup']} -d {device} 2>&1")
        assert "The caller is not east-kubelet.service" in output, output
    run("rbd create --size 8M rbd/foreign && rbd map rbd/foreign")
    foreign = run("rbd device list --format json | jq -r '.[] | select(.name == \"foreign\").device'")
    within_kubelet(f"mount --bind {foreign} {live}")
    assert "from another image" in losetup(f"-f {live}")
    within_kubelet(f"umount {live}")
    assert "Not a block volume of this worker" in losetup(f"-f {foreign}")
    run(f"rbd unmap {foreign}")
    other = run("truncate -s 1M /tmp/other && losetup -f --show /tmp/other")
    assert "belongs to another user" in losetup(f"-d {other}")
    run(f"losetup -d {other}")
    holds(["a"])
    machine.wait_until_succeeds("test -z \"$(systemctl list-units --failed --plain --no-legend '*-raw-block@*')\"", timeout=10)
with subtest("Restarts keep the Pod and exactly one loop device"):
    for command in ["restart east-kubelet", "kill -s KILL east-kubelet", "restart east-containerd"]:
        run(f"systemctl {command}")
        machine.sleep(2)
        restarted("east")
        holds(["a"])
    assert content("a") == "from-east"
    assert api("get pod a -o jsonpath='{.status.containerStatuses[0].restartCount}'") == "0"
with subtest("The drain and the collector learn that a raw block volume still uses the replaced key"):
    claim("shared", "ReadWriteMany")
    start("shared", "east", "shared")
    ready("shared")
    single = api("get pvc a -o jsonpath='{.spec.volumeName}'")
    shared = api("get pvc shared -o jsonpath='{.spec.volumeName}'")
    assert outdated("east") == []
    run("/etc/publish-b")
    assert outdated("east", [shared]) == [single]
    # This fixture stands in for the drain. A launcher's label proposes a
    # migration, which the real controller still has to verify with KubeVirt.
    api("label pod shared kubevirt.io=virt-launcher")
    assert outdated("east") == sorted([single, shared])
    api("delete pod shared --timeout=60s")
    mapped(1)
with subtest("Enabling another worker does not touch the first"):
    before = pid("east-kubelet")
    run("/run/current-system/specialisation/west/bin/switch-to-configuration test")
    restarted("west")
    assert pid("east-kubelet") == before
    assert capable("west") == (0, "v1\n")
    start("b", "west", "b")
    ready("b")
    holds(["a", "b"])
with subtest("A Pod deleted while kubelet is down leaves nothing behind, and its data moves on"):
    run("systemctl stop east-kubelet")
    api("delete pod a --wait=false")
    run("systemctl start east-kubelet")
    mapped(1)
    holds(["b"])
    assert released("east") and not released("west")
    assert outdated("east") == []
    start("moved", "west", "a")
    ready("moved")
    assert content("moved") == "from-east"
    holds(["b", "moved"])
with subtest("Filesystem claims still work on these workers"):
    for driver in drivers:
        create("PersistentVolumeClaim", driver, dict(
            storageClassName=driver, accessModes=["ReadWriteOnce"],
            resources=dict(requests=dict(storage="64Mi")),
        ))
    consume("east")
    mounts("east")
    holds(["b", "moved"])
    api("delete pod east --timeout=60s")
with subtest("The host does not activate a volume group inside a volume"):
    # Below kubelet's directory, the host ignores this file as well.
    image = "/var/lib/kubelet/plugins/guest"
    run(
        f"mkdir -p /var/lib/kubelet/plugins && truncate -s 16M {image} && L=$(losetup -f --show {image}) && "
        "vgcreate -qq guest $L && lvcreate -qq -an -Zn -l1 -n disk guest && losetup -d $L"
    )
    # containerd drops the rest of the input once the program closes its output,
    # as dd does. The shell keeps it open.
    api(f"exec -i b -- {box} sh -c '{box} dd of=/dev/xvda bs=1M conv=fsync status=none && {box} true' < {image}")
    api("delete pod b --timeout=60s")
    mapped(1)
    start("guest", "east", "b")
    ready("guest")
    run("udevadm settle")
    machine.sleep(2)
    assert run("dmsetup ls") == "No devices found"
    run(f"{ctl} exec guest -- {box} head -c 16777216 /dev/xvda | cmp - {image}")
with subtest("A cordon and an eviction, as of a drain, move a Pod only once its worker has released the device"):
    api("delete pod moved --timeout=60s")
    placed = {f"{restricted}isolation": "host", f"{restricted}raw-rbd": "v1"}
    for worker in workers:
        api(f"label node {node(worker)} " + " ".join(f"{label}={value}" for label, value in placed.items()))
    api(f"cordon {node('east')}")
    # The container ignores the signal to stop, so the evicted Pod runs on for a while.
    apps = dict(app="database")
    template = dict(metadata=dict(labels=apps), spec=writer("a", nodeSelector=placed, terminationGracePeriodSeconds=10))
    replicas = dict(apiVersion="apps/v1", kind="ReplicaSet", metadata=dict(name="database"),
                    spec=dict(replicas=1, selector=dict(matchLabels=apps), template=template))
    run(f"echo {shlex.quote(json.dumps(replicas))} | {ctl}create -f -")

    def settled(worker):
        """The one replica, once it is Ready there and the only one left."""
        query = f'(.items | length == 1) and (.items[0] | .spec.nodeName == "{node(worker)}" and .status.containerStatuses[0].ready)'
        wait(ctl + f"get pods -l app=database -o json | jq -e {shlex.quote(query)}")
        return api("get pods -l app=database -o jsonpath='{.items[0].metadata.name}'")

    old = settled("west")
    assert content(old) == "from-east"
    api(f"cordon {node('west')}")
    api(f"uncordon {node('east')}")
    eviction = dict(apiVersion="policy/v1", kind="Eviction", metadata=dict(name=old, namespace="default"))
    run(f"echo {shlex.quote(json.dumps(eviction))} | {ctl}create --raw /api/v1/namespaces/default/pods/{old}/eviction -f -")
    # The successor is on east already, and Kubernetes keeps the volume from
    # it while the worker of the evicted Pod holds it.
    successor = f'any(.items[]; .metadata.name != "{old}" and .spec.nodeName == "{node("east")}")'
    wait(ctl + f"get pods -l app=database -o json | jq -e {shlex.quote(successor)}")
    volume = api("get pvc a -o jsonpath='{.spec.volumeName}'")
    held = f'[.items[] | select(.spec.source.persistentVolumeName == "{volume}") | [.spec.nodeName, .status.attached]] == [["{node("west")}", true]]'
    run(ctl + f"get volumeattachments -o json | jq -e {shlex.quote(held)}")
    assert content(old) == "from-east"
    run("rbd device list --format json | jq -e 'length == 2'")
    new = settled("east")
    assert content(new) == "from-east"
    mapped(2)
    api("delete replicaset database --cascade=orphan --timeout=60s")
with subtest("Everything is released in the end"):
    api(f"delete pod guest {new} --grace-period=1 --timeout=60s")
    mapped(0)
    assert all(released(worker) for worker in workers)
    wait(ctl + "get volumeattachments -o json | jq -e '.items == []'")
