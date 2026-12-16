

selection = "/nix/var/nix/gcroots/idr-kubernetes-drain/worker/kubelet.json"
switch = "/run/booted-system/bin/switch-to-configuration test"
status = "idr-kubernetes-drain status | jq -e "
worker, name = workers[0], nodes[0]


def selected():
    return worker.succeed(f"jq -r .kubernetes {selection}").strip()


def describe():
    node = json.loads(api(f"get node {name} -o json"))
    assert not node["spec"].get("unschedulable", False)
    return node


with subtest("One maintenance turn takes a new budget and the previous version of kubelet"):
    api("wait --for=condition=Ready nodes --all --timeout=100s")
    # Answers the workers' Service probe.
    pod("server", nodes[1])
    api("wait --for=condition=Ready pod/server --timeout=150s")
    expose(nodes[1])
    worker.wait_until_succeeds(ready, timeout=timeout)
    original = describe()
    assert original["status"]["capacity"]["pods"] == "23" and selected() == versions[1]
    worker.succeed("/run/booted-system/specialisation/previous/bin/switch-to-configuration test", timeout=timeout)
    after = describe()
    assert after["metadata"]["uid"] == original["metadata"]["uid"]
    assert after["status"]["capacity"]["pods"] == "29" and selected() == versions[0]
    # The launcher added these mounts after the keeper's initial 23 slots.
    pid = worker.succeed("systemctl show -P MainPID worker-kubelet").strip()
    for view, mode in [("sandboxes", "rw"), ("pods", "rw"), ("containerd", "ro")]:
        flags = worker.succeed(f"findmnt -N {pid} -n -o VFS-OPTIONS -M /run/idr-worker/views/28/{view}")
        assert mode in flags.strip().split(","), (view, flags)

with subtest("A newer kubelet waits for the API servers while the old one runs on, also after a crash and a reboot"):
    create(dict(
        apiVersion="v1", kind="Pod", metadata=dict(name="kept"),
        # The host network spares a wait for Cilium.
        spec=dict(
            nodeName=name, automountServiceAccountToken=False, hostNetwork=True, terminationGracePeriodSeconds=0,
            containers=[dict(name="app", image="local.test/probe:v1", imagePullPolicy="Never", command=[box, "sleep", "86400"])],
        )
    ))
    api("wait --for=condition=Ready pod/kept --timeout=60s")
    container = "get pod kept -o jsonpath='{.status.containerStatuses[0].containerID}'"
    before = api(container)
    alpha.succeed("/run/booted-system/specialisation/emulate/bin/switch-to-configuration test")
    alpha.wait_until_succeeds(f"{ctl} get --raw=/version | grep -E '\"emulationMinor\": ?\"{older}\"'", timeout=timeout)
    worker.succeed(switch, timeout=timeout)
    waiting = f"""grep -F 'server_version="{versions[0]}",client_version="{versions[1]}",running_version="{versions[0]}"' /run/worker-version/metrics.prom"""
    worker.wait_until_succeeds(waiting, timeout=timedelta(seconds=20))
    worker.succeed("systemctl kill --signal=KILL worker-kubelet")
    worker.wait_until_succeeds("systemctl is-active worker-kubelet", timeout=timedelta(seconds=30))
    worker.wait_until_succeeds("idr-kubernetes-drain status | grep -F 'every API server has to run'", timeout=timeout)
    assert selected() == versions[0] and api(container) == before
    worker.succeed("sync")
    worker.crash()
    worker.start()
    worker.wait_until_succeeds("systemctl is-active worker-kubelet", timeout=timeout)
    worker.wait_until_succeeds(waiting, timeout=timedelta(seconds=20))
    assert selected() == versions[0]
    alpha.wait_until_succeeds(f"{ctl} exec kept -- {box} true", timeout=timeout)
    # The drain refuses to evict a Pod that nothing would replace.
    api("delete pod kept --timeout=60s")

with subtest("The newer kubelet takes over in the worker's turn, and gives way to the old one if it fails"):
    refusal = f"! test -e /run/broken-kubelet || test $(/run/current-system/sw/bin/jq -r .kubernetes {selection}) != {versions[1]}"
    worker.succeed(
        "touch /run/broken-kubelet; mkdir -p /run/systemd/system/worker-kubelet.service.d",
        f"echo {shlex.quote(refusal)} > /run/refuse-newer",
        "printf '[Service]\\nExecStartPre=/bin/sh /run/refuse-newer\\n' > /run/systemd/system/worker-kubelet.service.d/broken.conf",
        "systemctl daemon-reload",
    )
    alpha.succeed(switch)
    worker.wait_until_succeeds("journalctl -b -o cat | grep -F 'Returning to the previous kubelet of worker'", timeout=timeout)
    worker.wait_until_succeeds(status + "'.operation == null and (.status.result | startswith(\"failed\"))'", timeout=timeout)
    assert selected() == versions[0]
    worker.wait_until_succeeds(ready, timeout=timeout)
    assert describe()["status"]["capacity"]["pods"] == "29"
    # A new deployment tries again at once.
    worker.succeed("rm /run/broken-kubelet", switch, timeout=timeout)
    worker.wait_until_succeeds(status + "'.operation == null and .status.result == \"ready\"'", timeout=timeout)
    after = describe()
    assert after["metadata"]["uid"] == original["metadata"]["uid"]
    assert after["status"]["capacity"]["pods"] == "23" and selected() == versions[1]
    worker.wait_until_succeeds(ready, timeout=timeout)
