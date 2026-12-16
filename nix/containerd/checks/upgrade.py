import json
import shlex

units = ["native", "cri"]
image = "local.test/sleeper:v1"
ctr = "ctr -a /run/native/containerd.sock -n jobs"
cri = "crictl --config=/dev/null --runtime-endpoint=unix:///run/cri/containerd.sock --timeout=15s"


def get(cmd):
    return machine.succeed(cmd).strip()


def put(path, data):
    get(f"printf %s {shlex.quote(json.dumps(data))} > {path}")


def pid(unit):
    return get(f"systemctl show {unit}.service -p MainPID --value")


def exe(process):
    return get(f"readlink /proc/{process}/exe")


def parent(process):
    return get(f"awk '/^PPid:/{{print $2}}' /proc/{process}/status")


def root(unit, generation):
    return f"/run/{unit}/gcroots/{generation.rsplit('/', 1)[1]}"


def runc_of(unit):
    return get(f"readlink -f /run/idr-containerd-runc/{unit}/bin/runc")


def switch(tag):
    old = [pid(unit) for unit in units] if tag != "one" else []
    get(f"{systems[tag]}/bin/switch-to-configuration test >&2")
    for unit in units:
        machine.wait_for_unit(unit + ".service")
        assert pid(unit) not in old
        assert exe(pid(unit)).endswith(f"-test-containerd-{tag}/bin/containerd")
    return get(f"tr '\\0' '\\n' < /proc/{pid('native')}/environ | sed -n 's/^IDR_CONTAINERD_RUNTIME=//p'")


def registered(link, generation):
    roots = get("nix-store --gc --print-roots").splitlines()
    assert [link, "->", generation] in [shlex.split(line) for line in roots]


def pinned(unit, generation):
    link = root(unit, generation)
    assert get(f"readlink {link}") == generation
    registered(link, generation)


def binaries(generation, tag):
    daemon = get(f"readlink -f {generation}/bin/containerd")
    shim = get(f"readlink -f {generation}/bin/containerd-shim-runc-v2")
    runc = runc_of("native")
    assert daemon.endswith(f"-test-containerd-{tag}/bin/containerd")
    assert shim.endswith(f"-test-containerd-{tag}/bin/containerd-shim-runc-v2")
    assert runc.endswith(f"-test-runc-{tag}/bin/runc")
    for unit in units:
        pinned(unit, generation)
        assert exe(pid(unit)) == daemon
        assert runc_of(unit) == runc
    return daemon, shim, runc


def collect(*dead):
    get("nix-store --gc >/run/collection.log 2>&1 || { tail -60 /run/collection.log >&2; exit 1; }")
    for path in dead:
        machine.fail(f"test -e {path}")


def native_task(name):
    get(f"{ctr} run -d --annotation io.containerd.runc.v2.group=pair {image} {name}")
    return native_info(name)


def native_info(name):
    tasks = get(f"{ctr} tasks ls").splitlines()[1:]
    [process] = [line.split()[1] for line in tasks if line.split()[0] == name and "RUNNING" in line]
    return process, parent(process)


# Network mode 2 is the host's, 0 a namespace of the Pod's own.
def pod(name, network=2):
    spec = f"/run/{name}.json"
    get(f"mkdir -p /var/log/{name}")
    put(spec, dict(metadata=dict(name=name, namespace="default", uid=name, attempt=0),
                   log_directory=f"/var/log/{name}",
                   linux=dict(cgroup_parent="system.slice",
                              security_context=dict(namespace_options=dict(network=network)))))
    return get(f"{cri} runp {spec}"), spec


def lease(sandbox):
    sid, _ = sandbox
    address = json.loads(get(f"{cri} inspectp {sid}"))["status"]["network"]["ip"]
    return f"/var/lib/cri/cni/networks/test/{address}"


def container(sandbox, name):
    sid, spec = sandbox
    path = f"/run/{name}.json"
    put(path, dict(metadata=dict(name=name, attempt=0), image=dict(image=image),
                   command=[box, "sleep", "86400"], log_path=name + ".log"))
    cid = get(f"{cri} create --no-pull {sid} {path} {spec}")
    get(f"{cri} start {cid}")
    return cid, info(cid)


def info(cid):
    data = json.loads(get(f"{cri} inspect {cid}"))
    assert data["status"]["state"] == "CONTAINER_RUNNING"
    process = str(data["info"]["pid"])
    return process, parent(process)


def verify(person, shim):
    cid, original = person
    assert info(cid) == original
    assert exe(original[1]) == shim
    assert get(f"{cri} exec {cid} {box} echo alive") == "alive"


def watch_runc(path):
    get("rm -f /run/opened /run/watching")
    get(f"inotifywait -t 20 -e open --format %e {path} </dev/null >/run/opened 2>/run/watching &")
    machine.wait_until_succeeds("grep -q 'Watches established' /run/watching", timeout=10)


def observed():
    machine.wait_until_succeeds("grep -q OPEN /run/opened", timeout=10)


def remove_pod(sandbox):
    sid, _ = sandbox
    get(f"{cri} stopp {sid}")
    get(f"{cri} rmp {sid}")


def remove_native(name):
    get(f"{ctr} tasks rm -f {name}")
    get(f"{ctr} containers rm {name}")


def prune():
    get("systemctl start native-prune.service cri-prune.service")


machine.start()
machine.wait_for_unit("multi-user.target")
base = get("readlink -f /run/booted-system")
box = get("readlink -f /etc/busybox")
boot = get("nix-store -qR /run/booted-system").splitlines()
assert not any(system in boot for system in systems.values())
get(f"nix-store --realise {base} --add-root /run/test-base")
get(f"nix-store --realise {systems['three']} --add-root /run/test-next")

with subtest("start independent native and CRI workloads"):
    one = switch("one")
    first = binaries(one, "one")
    get("gzip -dc /etc/sleeper.tar.gz >/run/image.tar")
    get(f"{ctr} images import --local /run/image.tar")
    get("ctr -a /run/cri/containerd.sock -n k8s.io images import --local /run/image.tar")
    native = native_task("first")
    assert exe(native[1]) == first[1]
    alpha = pod("alpha")
    old = container(alpha, "old")
    verify(old, first[1])
    bundle = "/run/native/state/io.containerd.runtime.v2.task/jobs"
    assert get(f"cat {bundle}/first/shim-binary-path") == f"{one}/bin/containerd-shim-runc-v2"
    networked = pod("networked", network=0)
    address = lease(networked)
    get(f"test -f {address}")
    get("touch /run/accepting")

with subtest("upgrade with admission open, discard the first system and recover again"):
    # A new build of the CNI plugins needs no drain.
    two = switch("two")
    second = binaries(two, "two")
    assert all(a != b for a, b in zip(first, second))
    collect(systems["one"], first[2], plugins["one"])
    get("systemctl restart native cri")
    assert native_info("first") == native
    verify(old, first[1])
    # The new plugins release the address that the old ones assigned.
    remove_pod(networked)
    machine.fail(f"test -e {address}")
    beta = pod("beta")
    newer = container(beta, "newer")
    verify(newer, second[1])
    # The second bundle records a new path but joins the first shim.
    grouped = native_task("second")
    assert grouped[1] == native[1]
    assert get(f"cat {bundle}/second/shim-binary-path") == f"{two}/bin/containerd-shim-runc-v2"

with subtest("two prior shim generations survive GC and a second restart"):
    three = switch("three")
    third = binaries(three, "three")
    assert all(c not in [a, b] for a, b, c in zip(first, second, third))
    get("rm /run/test-next")
    prune()
    for unit in units:
        for gen in [one, two]:
            pinned(unit, gen)
    collect(systems["two"], second[2], plugins["two"])
    get("systemctl restart native cri")
    assert native_info("first") == native and native_info("second") == grouped
    assert json.loads(get(f"{cri} inspectp {alpha[0]}"))["status"]["state"] == "SANDBOX_READY"
    verify(old, first[1])
    verify(newer, second[1])
    # Shims of earlier generations call the deployed runc.
    watch_runc(third[2])
    sibling = container(alpha, "sibling")
    observed()
    assert sibling[1][1] == old[1][1]
    verify(sibling, first[1])
    watch_runc(third[2])
    verify(newer, second[1])
    observed()
    latest = pod("latest")
    verify(container(latest, "latest-task"), third[1])

with subtest("stale recovery paths fail before bundle deletion"):
    get("systemctl stop native")
    path = f"{bundle}/first/shim-binary-path"
    get(f"cp {path} /run/saved-shim")
    get(f"printf %s /run/missing-shim > {path}")
    machine.fail("systemctl start native")
    get("systemctl stop native")
    get("journalctl -b -u native.service -o cat | grep 'Missing or invalid saved shim executable'")
    assert get(f"cat {path}") == "/run/missing-shim"
    for gen in [one, two]:
        pinned("native", gen)
    get(f"cp /run/saved-shim {path}")
    get("systemctl start native")
    assert native_info("first") == native
    verify(old, first[1])

with subtest("each unit keeps its own process and saved-path holders"):
    foreign = "/run/native/gcroots/foreign"
    get(f"nix-store --realise {base} --add-root {foreign}")
    remove_pod(beta)
    prune()
    machine.fail(f"test -L {root('cri', two)}")
    pinned("native", two)
    # A matching filename alone does not give the service ownership.
    wrong = root("cri", two)
    get(f"nix-store --realise {base} --add-root {wrong}")
    prune()
    registered(wrong, base)
    get(f"rm {wrong}")
    collect()
    get("systemctl restart native")
    assert native_info("second") == grouped
    remove_native("first")
    prune()
    pinned("native", one)
    remove_pod(alpha)
    prune()
    machine.fail(f"test -L {root('cri', one)}")
    collect()
    watch_runc(third[2])
    assert get(f"{ctr} tasks exec --exec-id check second {box} echo still-here") == "still-here"
    observed()
    # Simulate interrupted deletion at both levels of the recovery scan.
    tombstones = [f"{bundle}/.deleted", f"{bundle}/../.old/job"]
    for directory in tombstones:
        get(f"mkdir -p {directory} && cp {bundle}/second/shim-binary-path {directory}/")
    remove_native("second")
    # Exercise automatic release, not just the cleanup command.
    machine.wait_until_succeeds(f"test ! -L {root('native', one)} && test ! -L {root('native', two)}", timeout=135)
    assert get(f"readlink {foreign}") == base
    collect(one, two, *first, *second)
    for directory in tombstones:
        get(f"test -f {directory}/shim-binary-path")
    get("systemctl restart native")
    for unit in units:
        pinned(unit, three)
        machine.wait_for_unit(unit + "-prune.timer")

with subtest("drained retirement releases the last owned roots"):
    remove_pod(latest)
    get("rm /run/accepting")
    get(f"{base}/bin/switch-to-configuration test >&2")
    registered(foreign, base)
    collect(systems["three"], three, *third, plugins["three"])
