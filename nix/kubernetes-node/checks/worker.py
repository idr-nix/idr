

with subtest("Hostname mTLS reaches the worker and both nodes use their own runtime"):
    api("wait --for=condition=Ready nodes --all --timeout=100s")
    for name in nodes:
        assert api(f"get --raw /api/v1/nodes/{name}/proxy/healthz") == "ok"
        if physical:
            # The slice's MemoryMax less systemReserved and the hard eviction threshold
            memory = json.loads(api(f"get node {name} -o json"))["status"]["allocatable"]["memory"]
            assert binary(memory) == 5 * 2**30 - 2 * 2**30 - 100 * 2**20, memory
        if not physical:
            taints = json.loads(api(f"get node {name} -o json"))["spec"]["taints"]
            assert any(t["key"] == "idr.io/worker-starting" and t["effect"] == "NoSchedule" for t in taints)
    if not physical:
        with subtest("A pending probe keeps the taint without blocking host activation"):
            joining = workers[0]
            joining.wait_until_succeeds("journalctl -b -u worker-admit -o cat | grep -F 'Waiting for the worker Service probe'", timeout=timeout)
            invocation = "systemctl show worker-admit -p InvocationID --value"
            attempt = joining.succeed(invocation)
            joining.succeed("/run/current-system/bin/switch-to-configuration test", timeout=timeout)
            assert attempt.strip() and joining.succeed(invocation) == attempt
            joining.succeed("systemctl is-active --quiet worker-admit")
            taints = json.loads(api(f"get node {nodes[0]} -o json"))["spec"]["taints"]
            assert any(t["key"] == "idr.io/worker-starting" for t in taints)
    # A trusted bootstrap Pod supplies the backend before ordinary admission.
    pod("server", nodes[1])
    api("wait --for=condition=Ready pod/server --timeout=150s")
    if not physical:
        # Boot while admission and the client are pending. Without the
        # registrar's CA this copy cannot enroll until after the crash.
        fresh = copy_worker(3)
    endpoints = expose(nodes[1])
    if not physical:
        for name in nodes:
            alpha.wait_until_succeeds(
                f"{ctl} get node {name} -o json | jq -e 'all(.spec.taints[]; .key != \"idr.io/worker-starting\")"
                ' and any(.spec.taints[]; .key == "test.idr/pool" and .value == "blue")\'',
                timeout=timeout,
            )
    pod_group = 2533
    pod("client", nodes[0], fsGroup=pod_group)
    api("wait --for=condition=Ready pod/client --timeout=150s")

with subtest("Pod IP and ClusterIP both route to a different VM"):
    network = "physical" if physical else "idr-mesh-worker"
    device = "eth1" if physical else "idr-mesh"
    outer = "ip" if physical else "ip6"
    client = workers[0]
    client.succeed(
        f"ip netns exec {network} tcpdump -pni {device} -c 1 '{outer} and udp dst port 8472' "
        "> /run/overlay-packet 2>/run/overlay-log </dev/null &"
    )
    client.wait_until_succeeds("grep 'listening on' /run/overlay-log")
    for ip, port in endpoints:
        alpha.wait_until_succeeds(f"{fetch(ip, port)} | grep -Fx {nodes[1]}", timeout=timedelta(seconds=30))
    client.wait_until_succeeds("test -s /run/overlay-packet", timeout=timedelta(seconds=5))
    if not physical:
        client.succeed(
            "ip netns exec idr-mesh-worker nft list chain inet idr_mesh_firewall mesh_input "
            "| grep -E 'untracked.*counter packets [1-9]'"
        )
    client.wait_until_succeeds(ready, timeout=timedelta(seconds=30))
    before = api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'")
    client.succeed("systemctl restart worker-containerd")
    client.wait_for_unit("worker-containerd-images")
    # The importer's new CRI connection can succeed while kubelet's
    # existing gRPC channel is still backing off after the restart.
    alpha.wait_until_succeeds(f"{ctl} exec client -- {box} true", timeout=timedelta(seconds=45))
    for ip, port in endpoints:
        assert alpha.succeed(fetch(ip, port)).strip() == nodes[1]
    assert before and before == api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'")

with subtest("The runtime runs as the worker's root and the client Pod in one of its slots"):
    runtime = json.loads(client.succeed("cat /run/idr-kubernetes-runtime/worker.json"))
    assert runtime["isolation"] == "userNamespace" and runtime["node"] == nodes[0]
    root = runtime["ids"]["root"]["uid"]
    segments = runtime["ids"]["map"]
    assert segments[0]["inside"] == 0 and segments[0]["host"] == root >= 524288
    if physical:
        assert all(s["host"] >= 524288 + 65536 for s in segments), segments

    def process_status(pid):
        return dict(line.split(":", 1) for line in client.succeed(f"cat /proc/{pid}/status").splitlines())

    holder = client.succeed("systemctl show worker-pods -P MainPID").strip()
    for pid in (holder, runtime["init"]["pid"]):
        status = process_status(pid)
        assert int(status["CapBnd"], 16) == int(status["CapEff"], 16) == 0
        assert int(status["NoNewPrivs"]) == 1 and int(status["Seccomp"]) == 2
    # A policy on this cgroup would deny devices to Pods below the holder.
    assert client.succeed("systemctl show worker-pods -P DevicePolicy").strip() == "auto"
    for unit in ["worker-namespaces", "worker-cilium"] + ([] if physical else ["idr-kubernetes-drain-shutdown"]):
        status = process_status(client.succeed(f"systemctl show {unit} -P MainPID").strip())
        assert int(status["NoNewPrivs"]) == 1 and int(status["Seccomp"]) == 2
        caps = client.succeed(f"capsh --decode={status['CapBnd'].strip()}").strip().split("=")[1].split(",")
        assert not {"cap_sys_module", "cap_sys_rawio", "cap_sys_boot", "cap_sys_time"}.intersection(caps)

    def main_pid(daemon):
        pid = client.succeed(f"systemctl show worker-{daemon} -p MainPID --value").strip()
        assert int(pid) > 1
        assert client.succeed(f"cat /proc/{pid}/comm").strip() == daemon.removeprefix("containerd-")
        assert client.succeed(f"stat -c %u:%g /proc/{pid}").strip() == f"{root}:{root}"
        client.succeed(f"test /proc/{pid}/ns/mnt -ef /proc/{runtime['init']['pid']}/ns/mnt")
        if daemon in ("kubelet", "containerd-nix-snapshotter"):
            status = process_status(pid)
            assert int(status["NoNewPrivs"]) == 1 and int(status["Seccomp"]) == 2
            caps = client.succeed(f"capsh --decode={status['CapBnd'].strip()}").strip().split("=")[1].split(",")
            permitted = {"cap_chown", "cap_dac_override", "cap_fowner"}
            if daemon == "kubelet":
                permitted.update(["cap_fsetid", "cap_sys_admin"])
                client.succeed(f"grep -E '^Max open files +1000000 +1000000 ' /proc/{pid}/limits")
            assert set(caps) == permitted
        return pid

    def crash(daemon):
        pid = main_pid(daemon)
        client.succeed(f"systemctl kill --kill-whom=main -s KILL worker-{daemon}")
        client.wait_until_succeeds(
            f"next=$(systemctl show worker-{daemon} -p MainPID --value) && "
            f"test \"$next\" -gt 1 && test \"$next\" != {pid} && systemctl is-active worker-{daemon}",
            timeout=timeout,
        )
        assert main_pid(daemon) != pid

    for daemon in ["kubelet", "containerd"]:
        pid = main_pid(daemon)
        assert client.succeed(f"cat /proc/{pid}/oom_score_adj").strip() == "-999", daemon
        client.succeed(f"test /proc/{pid}/ns/net -ef /run/netns/{network}")
        if not physical:
            assert client.succeed(f"systemctl show worker-{daemon} -P PrivateNetwork").strip() == "yes"
    # containerd raises the scores of containers to at least its own. This is
    # the one that it asks for a sandbox.
    assert client.succeed("cat /proc/$(pgrep -xo pause)/oom_score_adj").strip() == "-998"
    assert client.succeed("nsenter -t $(pgrep -x kubelet) -m cat /etc/worker-bound/file") == "bound"
    sleeper = client.succeed("pgrep -f 'sleep 86400'").split()[0]
    inside, first, count = map(int, client.succeed(f"cat /proc/{sleeper}/uid_map").split())
    assert (inside, count) == (0, 65536) and first != root
    assert any(s["host"] <= first < s["host"] + s["count"] for s in segments)
    assert client.succeed(f"cat /proc/{sleeper}/gid_map").split() == [str(inside), str(first), str(count)]
    # The daemon and shims can move processes within the same delegated tree.
    pods = "0::/system.slice/system-worker.slice/worker-pods.service"
    assert client.succeed(f"cat /proc/{sleeper}/cgroup").startswith(f"{pods}/kubepods/")
    assert client.succeed("cat /proc/$(pgrep -x containerd)/cgroup").strip() == f"{pods}/containerd"
    slots = runtime["ids"]["slots"]
    assert slots["maxPods"] <= slots["exposed"] <= slots["reserved"]
    assert client.succeed(capable).strip() == "v1"
    read = "dd of=/dev/null count=1 if="
    within = "systemd-run --quiet --wait --pipe --slice=system-worker.slice "
    client.succeed(read + "/dev/vda", within + read + "/dev/zero")
    client.fail(within + read + "/dev/vda")
    # Kubelet sets SGID so writes through the volume and its subPath both
    # inherit fsGroup. The worker's mapping applies on disk.
    api(f"exec client -- {box} sh -c 'echo isolated > /data/marker'")
    assert api(f"exec client -- {box} stat -c %u:%g /data/marker").strip() == f"0:{pod_group}"
    # The shim opens a subPath beneath the view and pins it only until runc has
    # created the container.
    api(f"exec client -- {box} sh -c 'echo beneath > /sub/marker'")
    assert api(f"exec client -- {box} stat -c %u:%g /data/sub/marker").strip() == f"0:{pod_group}"
    bundle = "/run/worker-containerd/state/io.containerd.runtime.v2.task/k8s.io/" + before.removeprefix("containerd://")
    client.succeed(f"test -f {bundle}/config.json && ! ls {bundle} | grep idr-subpath")
    uid = api("get pod client -o jsonpath='{.metadata.uid}'").strip()
    marker = f"{runtime['kubelet']['hostRoot']}/pods/{uid}/volumes/kubernetes.io~empty-dir/data/marker"
    assert client.succeed(f"stat -c %u:%g {marker}").strip() == f"{root}:{root + pod_group}"
    # Another kubelet on the machine would need ranges of its own with it.
    client.fail("getent passwd kubelet")
    status = json.loads(client.succeed("idr-kubernetes-ids status --json"))
    assert [w["unit"] for w in status["workers"]] == ["worker"] and status["workers"][0]["declared"]

if physical:
    with subtest("The shared-image proxy recovers without restarting containerd"):
        runtime_pid = main_pid("containerd")
        crash("containerd-nix-snapshotter")
        assert main_pid("containerd") == runtime_pid
        assert api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'") == before
else:
    with subtest("systemd restarts the daemon itself and the client's mounts survive"):
        # A sibling worker creates kubepods with its own UID and mode 0700.
        sibling = "/sys/fs/cgroup/system.slice/other-worker.service/kubepods"
        client.succeed(
            f"systemd-run --unit=other-worker -p Delegate=yes -p DelegateSubgroup=holder {box} sleep 86400",
            f"mkdir -m 0700 {sibling}",
        )
        for daemon in ["containerd", "kubelet"]:
            crash(daemon)
            alpha.wait_until_succeeds(f"{ctl} exec client -- {box} grep -x isolated /data/marker", timeout=timeout)
            assert api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'") == before
        proxy = f"{ctl} get --raw=/api/v1/nodes/{nodes[0]}/proxy"
        alpha.wait_until_succeeds(
            f"{proxy}/stats/summary | jq -e 'any(.node.systemContainers[]; .name == \"pods\" and .memory.workingSetBytes > 0)"
            " and any(.pods[]; .podRef.name == \"client\" and .cpu.usageCoreNanoSeconds > 0)'",
            timeout=timedelta(seconds=60),
        )
        for endpoint in ["resource", "cadvisor"]:
            alpha.wait_until_succeeds(
                f"{proxy}/metrics/{endpoint} | grep '^container_memory_working_set_bytes{{' | grep 'pod=\"client\"'",
                timeout=timedelta(seconds=30),
            )
        client.fail("journalctl -b -u worker-kubelet -o cat | grep -E 'Failed to start cAdvisor|Error initializing dynamic plugin prober'")
        client.succeed(f"test $(stat -c %a {sibling}) = 700", "systemctl stop other-worker")

    with subtest("An interrupted containerd start leaves the running Pods alone"):
        # The child has entered the Pods' cgroup but will never signal READY.
        starter, _, _, settings = shlex.split(capable)
        change = "/run/systemd/system/worker-containerd.service.d"
        config = f"[Service]\nExecStart=\nExecStart={starter} enter containerd {settings} -- {box} sleep 900\nRestart=no\n"
        client.succeed(
            "systemctl stop worker-containerd", f"mkdir -p {change}",
            f"printf %s {shlex.quote(config)} > {change}/pause.conf",
            "systemctl daemon-reload", "systemctl start --no-block worker-containerd",
        )
        record = "/run/idr-kubernetes-runtime/worker/program-containerd.json"
        client.wait_until_succeeds(f"grep -aq 'sleep' /proc/$(jq -r .state.pid {record})/cmdline", timeout=timeout)
        pending = client.succeed(f"jq -r .state.pid {record}").strip()
        client.succeed("systemctl kill -s KILL --kill-whom=control worker-containerd")
        client.wait_until_succeeds("systemctl is-failed worker-containerd", timeout=timeout)
        client.succeed(f"test ! -e /proc/{pending}", f"rm {change}/pause.conf", "systemctl daemon-reload", "systemctl start worker-containerd")
        alpha.wait_until_succeeds(f"{ctl} exec client -- {box} grep -x beneath /sub/marker", timeout=timeout)
        assert api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'") == before

if physical:
    with subtest("A host-mode worker keeps host root and gives Pods ranges of its own reservation"):
        west = workers[1]
        runtime = json.loads(west.succeed("cat /run/idr-kubernetes-runtime/worker.json"))
        assert runtime["isolation"] == "host" and runtime["init"] is None and runtime["ids"]["map"] == []
        for daemon in ["kubelet", "containerd"]:
            pid = west.succeed(f"pgrep -x {daemon}").split()[0]
            assert int(west.succeed(f"stat -c %u /proc/{pid}")) == 0, daemon
        first = runtime["ids"]["slots"]["first"]
        assert first > 524288 and first % 65536 == 0
        kubelet = west.succeed("pgrep -x kubelet").split()[0]
        subuid = west.succeed(f"nsenter -t {kubelet} -m cat /etc/subuid").strip()
        assert subuid == f"kubelet:{first}:{runtime['ids']['slots']['exposed'] * 65536}", subuid
        containerd = west.succeed("pgrep -x containerd").split()[0]
        assert west.succeed(f"nsenter -t {containerd} -u hostname").strip() == nodes[1]
        assert west.succeed("hostname").strip() != nodes[1]

    with subtest("A restarted keeper adopts the running worker init and its Pods"):
        description = "cat /run/idr-kubernetes-runtime/worker.json"
        init = json.loads(client.succeed(description))["init"]
        container = api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'")
        client.succeed("systemctl restart worker-namespaces")
        keeper = client.succeed("systemctl show worker-namespaces -p InvocationID --value").strip()
        client.wait_until_succeeds(
            f"journalctl _SYSTEMD_INVOCATION_ID={keeper} -o cat | grep -F 'Adopted the running worker init'",
            timeout=timedelta(seconds=10),
        )
        assert json.loads(client.succeed(description))["init"] == init
        client.wait_until_succeeds(ready, timeout=timeout)
        alpha.wait_until_succeeds(f"{ctl} exec client -- {box} true", timeout=timedelta(seconds=45))
        assert api("get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'") == container
        for ip, port in endpoints:
            assert alpha.succeed(fetch(ip, port)).strip() == nodes[1]

    with subtest("Shared-store images run in a worker with a user namespace and keep their roots"):
        assert client.succeed("stat --file-system --format=%T /nix/store").strip() == "ext2/ext3"
        create(dict(apiVersion="node.k8s.io/v1", kind="RuntimeClass", metadata=dict(name="nix"), handler="nix"))
        stored("stored", "local.test/store:shared")
        api("wait --for=condition=Ready pod/stored --timeout=60s")
        assert api(f"exec stored -- {box} cat /share/color") == "shared"
        # Looking up groups in the last store mount can also silently miss them.
        assert "1234" in api(f"exec stored -- {box} grep ^Groups: /proc/1/status").split()
        assert store["roots"] in client.succeed(f"nix-store -q --roots {store['shared']}")
        # As Pod isolation makes every ordinary Pod: in a slot of the worker.
        stored("mapped", "local.test/store:shared", host_users=False)
        api("wait --for=condition=Ready pod/mapped --timeout=60s")
        assert api(f"exec mapped -- {box} stat -c %u:%g /share/color") == "0:0"
        api(f"exec mapped -- {box} sh -c 'echo mapped > /written'")
        assert api(f"exec mapped -- {box} cat /written") == "mapped"
        # Snapshot removal must also work for private Pod data and for
        # another user's files below a sticky directory.
        api(f"exec mapped -- {box} sh -ec '{box} mkdir /private /sticky; echo x >/private/test; "
            f"{box} chmod 000 /private; echo y >/sticky/test; {box} chown 43:43 /sticky/test; "
            f"{box} chown 42:42 /sticky; {box} chmod 1777 /sticky'")
        snapshots = store["roots"].removesuffix("gcroots/") + "snapshots"
        layer = client.succeed(f"find {snapshots} -path '*/fs/sticky/test'").strip().removesuffix("/sticky/test")
        assert layer.startswith(snapshots + "/") and "\n" not in layer
        client.succeed(f"test -f {layer}/private/test")
        # The second column of uid_map is relative to each namespace's
        # parent. Equal numbers there need not mean the same user.
        userns = f"{box} readlink /proc/self/ns/user"
        assert api(f"exec mapped -- {userns}") != api(f"exec stored -- {userns}")
        inside, first, count = map(int, api(f"exec mapped -- {box} cat /proc/self/uid_map").split())
        assert (inside, count) == (0, 65536) and first >= 65536
        # Publish a signed closure and an unsigned one, then drop both from the store.
        archives = f"{store['archive']} {store['unsignedArchive']}"
        client.succeed(
            f"echo '{store['key']}' > /run/test-key",
            f"nix store sign -k /run/test-key -r {store['archive']}",
            f"nix copy --to file:///run/cache {archives}",
            f"nix-store --delete {archives} {store['closure']} {store['payload']}",
            f"systemd-run --unit=test-cache $(command -v ip) netns exec physical {box} httpd -f -p 127.0.0.1:5001 -h /run/cache",
        )
        client.wait_until_succeeds("ip netns exec physical ss -lnt | grep -F 127.0.0.1:5001")
        stored("cached", store["image"], pull="IfNotPresent")
        api("wait --for=condition=Ready pod/cached --timeout=90s")
        assert api(f"exec cached -- {box} cat /share/color") == "remote"
        # Only the snapshotter's root keeps the cached closure.
        assert store["roots"] in client.succeed(f"nix-store -q --roots {store['closure']}")
        client.fail(f"nix-store --delete {store['closure']}")
        stored("refused", store["unsignedImage"], pull="IfNotPresent")
        alpha.wait_until_succeeds(
            f"{ctl} get pod refused -o jsonpath='{{.status.containerStatuses[0].state.waiting.reason}}' | grep -E 'ErrImagePull|ImagePullBackOff'",
            timeout=timedelta(seconds=60),
        )
        client.succeed(f"test ! -e {store['unsignedArchive']}")
        assert api(f"exec stored -- {box} cat /share/color") == "shared"
        api("delete pod stored mapped cached refused --wait=false")
        client.wait_until_succeeds(f"test ! -e {layer}", timeout=timeout)

if physical:
    with subtest("A live worker keeps its IDs even with confirmation"):
        book = "cat /var/lib/idr-kubernetes-ids/reservations.json"
        reserved = client.succeed(book)
        evidence = client.fail("idr-kubernetes-ids retire worker --confirm 2>&1")
        assert "declared in this configuration: yes" in evidence, evidence
        assert "/var/log/idr-kubelet/worker-kubelet/pods:" in evidence, evidence
        assert client.succeed(book) == reserved

    with subtest("A switch cannot give a worker's host IDs to another user"):
        before = client.succeed("cat /etc/subuid /var/lib/idr-kubernetes-ids/reservations.json")
        output = client.fail("/run/booted-system/specialisation/overlap/bin/switch-to-configuration test 2>&1")
        assert "builds gets 1048576-1114111" in output, output
        assert "container reserved gets 1114112-1179647" in output, output
        assert "group archive gets 1179648-1179648" in output, output
        assert client.succeed("cat /etc/subuid /var/lib/idr-kubernetes-ids/reservations.json") == before

    with subtest("A switch cannot raise podSlots beyond the free host IDs"):
        output = client.fail("/run/booted-system/specialisation/crowded/bin/switch-to-configuration boot 2>&1")
        assert "cannot reserve IDs for worker worker: only 0 free IDs remain" in output, output

if physical:
    with subtest("A preissued worker without a drain authority refuses a disruptive switch"):
        limit = "systemctl show system-worker.slice -p MemoryMax --value"
        assert int(client.succeed(limit)) == 5 * 1024**3
        output = client.fail("/run/booted-system/specialisation/changed/bin/switch-to-configuration test 2>&1")
        assert "Enable worker rolling" in output, output
        assert int(client.succeed(limit)) == 5 * 1024**3
        assert alpha.succeed(fetch(*endpoints[0])).strip() == nodes[1]

    with subtest("Enabling polkit lets an isolated kubelet terminate Pods at shutdown without a controller"):
        inhibitors = "busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager ListInhibitors"
        client_id = "get pod client -o jsonpath='{.status.containerStatuses[0].containerID}'"
        previous_id = api(client_id)
        client.fail(inhibitors + ' | grep -F "kubelet"')
        client.succeed("/run/booted-system/specialisation/graceful/bin/switch-to-configuration test", timeout=timeout)
        client.wait_until_succeeds(inhibitors + ' | grep -F "kubelet"', timeout=timedelta(seconds=30))
        assert previous_id and api(client_id) == previous_id
        client.succeed("systemctl reboot")
        client.wait_for_shutdown(timeout=timeout)
        assert api("get pod client -o jsonpath='{.status.reason}'") == "Terminated"
else:
    with subtest("A missing worker keeps its reservation and returns with its own key"):
        owners = [binding(worker) for worker in workers]
        assert len({owner["publicKey"] for owner in owners}) == 2
        records = [registration(owner) for owner in owners]
        for machine, record in zip(workers, records, strict=True):
            assert record == by_family(json.loads(machine.succeed(f"cat {identity}"))["nodeIPs"])
        for family in [4, 6]:
            assert records[0][family] != records[1][family]
        # Lose the VM without deregistration. Its disk and the cluster's
        # reservation must survive the absence independently.
        client.succeed("sync")
        client.crash()
        trust(fresh)
        third = binding(fresh)
        assert third["nodeName"] not in nodes
        assert third["publicKey"] not in [o["publicKey"] for o in owners]
        assert registration(owners[0]) == records[0]
        assert registration(third)[4] not in [r[4] for r in records]
        fresh_name = third["nodeName"]
        api(f"""patch node {fresh_name} --type=merge -p '{{"spec":{{"podCIDR":"10.61.4.0/24","podCIDRs":["10.61.4.0/24","fd63:4::/112"]}}}}'""")
        # The control plane still runs the previous minor version when the
        # worker returns with the current one.
        alpha.succeed("/run/booted-system/specialisation/emulate/bin/switch-to-configuration test")
        alpha.wait_until_succeeds(f"{ctl} get --raw=/version | grep -E '\"emulationMinor\": ?\"{older}\"'", timeout=timeout)
        client.start()
        assert binding(client) == owners[0]
        with subtest("After a boot, kubelet waits for API servers of its version without failing deployments"):
            client.wait_until_succeeds("journalctl -b -u worker-version -o cat | grep -F 'older than kubelet'", timeout=timeout)
            client.succeed("grep -F 'reason=\"older\"' /run/worker-version/metrics.prom")
            gate = client.succeed("systemctl show worker-version -p InvocationID --value")
            client.fail("systemctl is-active worker-kubelet")
            client.succeed("/run/booted-system/specialisation/routine/bin/switch-to-configuration test", timeout=timeout)
            assert client.succeed("systemctl show worker-version -p InvocationID --value") == gate
            client.fail("systemctl is-active worker-kubelet")
            alpha.succeed("/run/booted-system/bin/switch-to-configuration test")
            client.wait_until_succeeds("systemctl is-active worker-kubelet", timeout=timeout)
            client.succeed("grep -F idr_kubernetes_worker_version_wait_seconds /run/worker-version/metrics.prom")
        assert registration(owners[0])[4] == records[0][4]
        assert json.loads(api(f"get node {nodes[0]} -o json"))["metadata"]["uid"] == owners[0]["nodeUID"]

    with subtest("A change of isolation drains the worker and gives host root an empty image store"):
        # The returning client's network can come up during this turn.
        fresh.wait_until_succeeds(ready, timeout=timeout)
        api(f"wait --for=condition=Ready node/{fresh_name} --timeout=40s")
        # Stopping Cilium mid-compile can cost its full shutdown timeout.
        fresh.wait_until_succeeds(
            "nsenter -t $(systemctl show -P MainPID worker-cilium) -m -n -r -- /usr/bin/cilium-dbg endpoint list -o json "
            "| jq -e 'any(.[]; .status.state == \"ready\")'",
            timeout=timeout,
        )
        images = "/var/lib/worker-containerd"
        metadata = f"stat -c %u {images}/io.containerd.metadata.v1.bolt/meta.db"
        worker_root = fresh.succeed(metadata).strip()
        assert worker_root != "0"
        # As a Pod that ended without a drain leaves it, in the first slot of
        # the worker's own numbering. Kubelet removes it while it runs.
        slot = [dict(containerId=0, hostId=65536, length=65536)]
        pods = json.loads(fresh.succeed("cat /run/idr-kubernetes-runtime/worker.json"))["kubelet"]["hostRoot"] + "/pods"
        record = shlex.quote(json.dumps(dict(uidMappings=slot, gidMappings=slot)))
        fresh.succeed(
            f"echo {record} > /run/left-userns",
            "mkdir -p /run/systemd/system/worker-namespaces.service.d",
            "printf '[Service]\\nExecStopPost=/run/current-system/sw/bin/install -D /run/left-userns "
            f"{pods}/00000000-0000-4000-8000-000000000000/userns\\n' > /run/systemd/system/worker-namespaces.service.d/left.conf",
            "systemctl daemon-reload",
        )
        fresh.succeed("/run/booted-system/specialisation/host/bin/switch-to-configuration test", timeout=timeout)
        assert json.loads(fresh.succeed("cat /run/idr-kubernetes-runtime/worker.json"))["isolation"] == "host"
        fresh.succeed(f"journalctl -u worker-namespaces -o cat | grep -F 'Emptying {images}'")
        fresh.succeed("journalctl -u worker-namespaces -o cat | grep -F 'Removed the recorded ID ranges of'")
        assert fresh.succeed(metadata).strip() == "0"
        assert fresh.succeed(f"find {images} -xdev -uid {worker_root} | head -1") == ""
        fresh.wait_until_succeeds(ready, timeout=timeout)
        assert not json.loads(api(f"get node {fresh_name} -o json"))["spec"].get("unschedulable", False)
        create(dict(
            apiVersion="v1", kind="Pod", metadata=dict(name="rooted"),
            spec=dict(
                nodeName=fresh_name, automountServiceAccountToken=False, dnsPolicy="Default",
                terminationGracePeriodSeconds=0,
                containers=[dict(name="app", image="local.test/probe:v1", imagePullPolicy="Never", command=[box, "sleep", "86400"])],
            )
        ))
        api("wait --for=condition=Ready pod/rooted --timeout=60s")
        client.wait_until_succeeds(ready, timeout=timeout)
        alpha.wait_until_succeeds(f"{fetch(*endpoints[-1])} | grep -Fx {nodes[1]}", timeout=timeout)
        assert alpha.succeed(fetch(*endpoints[0])).strip() == nodes[1]

    with subtest("An authorized API peer without a NodePort grant cannot reach the same backend"):
        for worker in workers:
            address = by_family(json.loads(worker.succeed(f"cat {identity}"))["nodeIPs"])[6]
            alpha.fail(f"ip netns exec idr-mesh-api curl -g -sS --max-time 3 http://[{address}]:31080/")
