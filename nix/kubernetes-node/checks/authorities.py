assert follower is not None
worker, name = workers[1], nodes[1]
client = f"/var/lib/idr-kubelet/worker-kubelet/pki/{name}/kubelet-client-current.pem"
serving = "/var/lib/idr-kubernetes-node/worker/enrollment/serving/pair.pem"
followed = "/run/api-authorities"


def invocation(machine, service):
    return machine.succeed(f"systemctl show {service} -p InvocationID --value").strip()


def container():
    return json.loads(api("get pod server -o json"))["status"]["containerStatuses"][0]["containerID"]


def verify(ca, certificate):
    return f"openssl verify -partial_chain -CAfile {ca} {certificate}"


with subtest("Both API servers accept the original client and serving credentials"):
    api("wait --for=condition=Ready nodes --all --timeout=120s")
    pod("server", nodes[1])
    api("wait --for=condition=Ready pod/server --timeout=120s")
    expose(nodes[1])
    worker.wait_until_succeeds(ready, timeout=timeout)
    alpha.wait_until_succeeds(f"{ctl} exec server -- {box} true", timeout=timeout)
    original = container()
    uid = json.loads(api(f"get node {name} -o json"))["metadata"]["uid"]
    peer = invocation(follower, "api")
    assert peer
    for kind in ("client", "serving"):
        follower.succeed(verify(f"{followed}/{kind}.pem", f"/etc/first-{kind}.crt"))
        cert = alpha.succeed(f"cat /etc/latest-{kind}.crt")
        worker.succeed(f"printf %s {shlex.quote(cert)} > /run/latest-{kind}.crt")


def replace(generation, kind, file):
    alpha.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=timeout)
    bundle = f"{followed}/{kind}.pem"
    follower.wait_until_succeeds(verify(bundle, f"/etc/latest-{kind}.crt"), timeout=30)
    old = verify(bundle, f"/etc/first-{kind}.crt")
    if kind == "client":
        follower.succeed(old)
        follower.wait_until_succeeds("! systemctl is-active signer", timeout=30)
    else:
        follower.fail(old)
    worker.wait_until_succeeds(verify(f"/run/latest-{kind}.crt", file), timeout=timeout)
    follower.wait_until_succeeds("! " + old, timeout=60)
    worker.wait_until_succeeds(ready, timeout=timeout)
    alpha.wait_until_succeeds(f"{ctl} exec server -- {box} true", timeout=timeout)
    assert json.loads(api(f"get node {name} -o json"))["metadata"]["uid"] == uid
    assert container() == original


with subtest("Client trust changes live, including on the undeployed control plane"):
    prior = invocation(worker, "worker-kubelet")
    replace("replace", "client", client)
    assert invocation(follower, "api") == peer
    assert invocation(worker, "worker-kubelet") != prior

with subtest("The HTTPS authority changes with zero grace and both APIs restart"):
    before = invocation(alpha, "api")
    replace("immediate", "serving", serving)
    for control, old in [(alpha, before), (follower, peer)]:
        # The old invocation is still active while it waits for its turn.
        control.wait_until_succeeds(
            f"cmp {followed}/serving.pem /run/credentials/api.service/idr-kubelet-ca && systemctl is-active api",
            timeout=timedelta(seconds=90),
        )
        assert invocation(control, "api") != old
