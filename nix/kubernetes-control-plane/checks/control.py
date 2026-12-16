import base64
import json
import shlex
from datetime import timedelta

run = machine.succeed
wait = machine.wait_until_succeeds
ctl = "kubectl --kubeconfig=/etc/admin "
worker = "east.222222222222.mesh"
pki = "/run/fixture"
timeout = timedelta(seconds=60)
ready = ctl + "get --raw=/readyz"
endpoint = "https://api.test:6443"


def issue(name, subject, san="", ca="ca"):
    usage = "serverAuth -addext subjectAltName=" + san if san else "clientAuth"
    run(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={subject} -keyout {name}.key -out {name}.crt -CA {ca}.crt -CAkey {ca}.key "
        f"-addext extendedKeyUsage={usage}"
    )


def invocation(name):
    return run(f"systemctl show {name} -p InvocationID --value").strip()


def switch(specialisation=None):
    before = invocation("api")
    system = "/run/booted-system" + (f"/specialisation/{specialisation}" if specialisation else "")
    run(f"{system}/bin/switch-to-configuration test")
    wait(ready, timeout=timeout)
    assert invocation("api") != before


def kid(name):
    return json.loads(base64.urlsafe_b64decode(run(f"cut -d. -f1 /run/{name}").strip() + "==="))["kid"]


def tokens(name, previous=None):
    # As the registrar issues them: one bound to the worker's Node, with
    # which its kubelet bootstraps, and one for an agent. They are signed
    # with the new key once the API server has it.
    node = run(ctl + f"get node {worker} -o jsonpath='{{.metadata.uid}}'")

    def signed(_):
        run(ctl + f"create token reader --duration=1h > /run/{name}-agent",
            ctl + f"create token reader --duration=1h --bound-object-kind=Node --bound-object-name={worker} "
            f"--bound-object-uid={node} > /run/{name}-bootstrap")
        return kid(f"{name}-agent") != previous

    retry(signed, timeout=timeout)
    assert kid(f"{name}-bootstrap") == kid(f"{name}-agent")
    return [f"{name}-agent", f"{name}-bootstrap"]


def authenticated(names, code="200"):
    for name in names:
        wait(f"test \"$(curl -sS --cacert {pki}/ca.crt -o /dev/null -w '%{{http_code}}' "
             f"-H \"Authorization: Bearer $(cat /run/{name})\" {endpoint}/api)\" = {code}", timeout=timeout)


def holder(service):
    return ctl + f"get lease -n kube-system kube-{service} -o jsonpath='{{.spec.holderIdentity}}'"


machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("runtime.service")
run("/run/booted-system/specialisation/behind/bin/switch-to-configuration test")
run(
    "gzip -dc /etc/image.tar.gz | ctr -a /run/runtime/containerd.sock -n k8s.io images import --local -",
    f"install -d -m 0711 {pki}",
)
for ca in ["ca", "worker-ca", "store-ca", "proxy-ca"]:
    run(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={ca} -addext basicConstraints=critical,CA:TRUE -keyout {ca}.key -out {ca}.crt"
    )
issue("api", "api", "DNS:api.test,IP:10.96.0.1")
issue("store", "store", "IP:127.0.0.1", "store-ca")
issue("store-client", "api", ca="store-ca")
issue("proxy", "front-proxy", ca="proxy-ca")
issue("admin", "admin/O=system:masters")
issue("caller", "caller")
issue("worker", f"system:node:{worker}/O=system:nodes")
issue("worker-server", "worker", "IP:192.0.2.10", "worker-ca")
for component in ["kube-controller-manager", "kube-scheduler"]:
    issue(component, "system:" + component)
run(f"cd {pki} && chmod 0440 *.key && systemd-tmpfiles --create --prefix={pki}",
    "systemctl start store", "touch /run/enable-api", "systemctl start api")
wait(ready, timeout=timeout)

with subtest("The controller manager and scheduler can follow an older API during a switch"):
    held = ["manager", "scheduler"]
    current = json.loads(run(ctl + "get --raw=/version"))
    minor = int(current["minor"].rstrip("+"))
    earlier = str(minor - 2)
    assert current["emulationMinor"] == earlier
    wait(ctl + "get namespace default", timeout=timeout)
    labels = {"app": "probe"}
    deployment = {
        "apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "probe"},
        "spec": {"replicas": 0, "selector": {"matchLabels": labels}, "template": {"metadata": {"labels": labels},
                 "spec": {"hostNetwork": True, "containers": [
                     {"name": "work", "image": "local.test/probe:v1", "imagePullPolicy": "Never"}
                 ]}}}
    }
    created = json.loads(run(f"echo {shlex.quote(json.dumps(deployment))} | {ctl}create -f - -o json"))
    uid = created["metadata"]["uid"]
    run("systemctl start manager scheduler second-manager")
    for unit in held + ["second-manager"]:
        wait(f"systemctl is-active {unit}", timeout=timeout)
    run("systemctl stop second-manager")
    # As in a live switch before the API server's turn.
    run("/run/booted-system/specialisation/ahead/bin/switch-to-configuration test")
    def following(version):
        for unit in held:
            wait(f"systemctl is-active {unit} && grep -Fx {current['major']}.{version} /run/{unit}-version/passed && "
                 f"grep -aF -- '--emulated-version={current['major']}.{version}' /proc/$(systemctl show {unit} -p MainPID --value)/cmdline",
                 timeout=timeout)

    following(earlier)

with subtest("An explicit pin cannot jump two minors, including at a cold start"):
    original = invocation("api")
    reason = "Change one minor version at a time"
    pinned = "/run/booted-system/specialisation/pinned/bin/switch-to-configuration test"
    refused = machine.fail(pinned + " 2>&1")
    assert reason in refused and invocation("api") == original, refused
    run(ready)
    run("systemctl stop api", "rm /run/enable-api", pinned, "touch /run/enable-api")
    machine.fail("systemctl start api")
    run("systemctl stop api")
    wait(f"journalctl -b -u api -o cat | grep -F '{reason}'", timeout=timeout)
    run("systemctl reset-failed api", "rm /run/enable-api")

with subtest("An older peer holds a skipped upgrade until its deployment, then both take each step"):
    run("/run/booted-system/specialisation/partial/bin/switch-to-configuration test",
        "touch /run/enable-api", "systemctl start peer", "systemctl start api")
    peer = ctl + "--server=https://192.0.2.11:6443 --tls-server-name=api.test "
    wait(ready, timeout=timeout)
    wait(peer + "get --raw=/readyz", timeout=timeout)
    assert json.loads(run(ctl + "get --raw=/version"))["emulationMinor"] == earlier
    assert json.loads(run(peer + "get --raw=/version"))["emulationMinor"] == earlier
    run(ctl + "label deployment/probe step=kept")
    marker = f"get deployment/probe -o json | jq -e '.metadata.uid == \"{uid}\" and .metadata.labels.step == \"kept\"'"
    wait(peer + marker, timeout=timeout)
    following(earlier)
    stale = invocation("api")
    run("/run/booted-system/specialisation/upgrade/bin/switch-to-configuration test")
    for command in [ctl, peer]:
        wait(command + "get --raw=/version | jq -e '(.emulationMinor // .minor | tonumber) == " + str(minor) + "'",
             timeout=timedelta(seconds=180))
        run(command + marker)
    assert invocation("api") != stale
    for unit in ("api", "peer"):
        steps = run(f"journalctl -u {unit} -o cat | grep 'Starting Kubernetes API at'").splitlines()
        assert steps[-2:] == [f"Starting Kubernetes API at {current['major']}.{v}" for v in (minor - 1, minor)], steps
    following(minor)
    for unit in held:
        run(f"grep -F idr_kubernetes_control_plane_version_wait_seconds /run/{unit}-version/metrics.prom")
    # Its version changed too, but it was stopped on purpose.
    wait(f"grep -Fx {current['major']}.{minor} /run/second-manager-version/passed && "
         "test $(systemctl show second-manager-version -p SubState --value) = exited", timeout=timeout)
    machine.fail("systemctl is-active second-manager")
    run("systemctl stop peer", "/run/booted-system/bin/switch-to-configuration test")

with subtest("Loki reports six failures on one machine and slow or expensive version checks"):
    failure = run("journalctl -u api -o cat | grep -F 'api.service: Failed with result' | tail -1").strip()
    assert failure
    start = int(run("date +%s%N")) - 10**9

    def samples(host, count, elapsed, cpu):
        messages = [failure] * count + [f"api_version_guard phase=start elapsed_seconds={elapsed} cpu_seconds={cpu}"]
        return {"stream": {"source": "api", "machine": host},
                "values": [[str(start + n * 1000000), line] for n, line in enumerate(messages)]}

    loki = "curl -fsS -H 'X-Scope-OrgID: test' http://127.0.0.1:3100/loki/api/v1/"
    payload = json.dumps({"streams": [samples("a", 6, 1, 0.1), samples("b", 5, 6, 0.1), samples("c", 0, 2, 1.1)]})
    wait("curl -fsS http://127.0.0.1:3100/ready", timeout=timeout)
    run(loki + "push --json " + shlex.quote(payload))
    wait(loki + "query -G --data-urlencode query@/etc/failure.logql | jq -e "
         "'.data.result | length == 1 and .[0].metric == {source:\"api\", machine:\"a\"} and .[0].value[1] == \"6\"'",
         timeout=timeout)
    wait(loki + "query -G --data-urlencode query@/etc/cost.logql | jq -e "
         "'[.data.result[].metric.machine] | sort == [\"b\", \"c\"]'", timeout=timeout)

with subtest("A replacement serving pair reaches fresh connections without restarting the API"):
    original = invocation("api")
    probe = "openssl s_client -connect api.test:6443 -servername api.test </dev/null 2>/dev/null | openssl x509 -noout -serial"
    serial = run(probe)
    issue("new", "api", "DNS:api.test,IP:10.96.0.1")
    for suffix in ["crt", "key"]:
        run(f"cd {pki} && chgrp --reference=api.{suffix} new.{suffix} && chmod 0440 new.{suffix} && mv new.{suffix} api.{suffix}")
    wait(f'test "$({probe})" = "$(openssl x509 -in {pki}/api.crt -noout -serial)"', timeout=timeout)
    assert run(probe) != serial and invocation("api") == original
    assert run(f"curl -sS --cacert {pki}/ca.crt -o /dev/null -w '%{{http_code}}' {endpoint}/api") == "401"
    machine.fail(ctl + "--tls-server-name=wrong.test get --raw=/readyz")
    machine.fail(ctl + "--as=system:kube-scheduler get secrets")
    wait(ctl + """get cm -n kube-system extension-apiserver-authentication -o json """
         """| jq -j '.data["requestheader-client-ca-file"]' | cmp - /run/fixture/proxy-ca.crt""", timeout=timeout)
    run(ready)

with subtest("Standard controller credentials publish the root and allocate a worker Pod CIDR"):
    run(ctl + "create clusterrolebinding callers --clusterrole=system:kubelet-api-admin --user=caller",
        "systemctl start manager scheduler worker")
    wait(ctl + "get serviceaccount default", timeout=timeout)
    wait(ctl + """get cm kube-root-ca.crt -o json | jq -j '.data["ca.crt"]' | cmp - /run/fixture/ca.crt""", timeout=timeout)
    wait(ctl + f"get node {worker} -o jsonpath='{{.spec.podCIDR}}' | grep '^10.61.'", timeout=timeout)
    run(ctl + f"wait --for=condition=Ready node/{worker} --timeout=60s")
    health = ctl + f"get --raw=/api/v1/nodes/{worker}/proxy/healthz"
    denied = machine.fail(health + " 2>&1")
    assert "x509:" in denied and worker in denied, denied
    issue("worker-next", "worker", f"DNS:{worker}", "worker-ca")
    run(f"cd {pki} && mv worker-next.crt worker-server.crt && mv worker-next.key worker-server.key")
    wait(health, timeout=timeout)
    wait(ctl + "get lease -n kube-system kube-scheduler", timeout=timeout)
    leases = {name: run(holder(name)) for name in ["controller-manager", "scheduler"]}
    assert all(leases.values())
    run("systemctl start second-manager second-scheduler")

with subtest("A real Deployment schedules offline and survives separate leadership changes"):
    rollout = ctl + "rollout status deployment/probe --timeout=70s"
    run(ctl + "scale deployment/probe --replicas=1", rollout)
    pods = ctl + "get pods -l app=probe -o json"
    first = json.loads(run(pods))["items"][0]
    assert first["spec"]["nodeName"] == worker and first["metadata"]["ownerReferences"][0]["kind"] == "ReplicaSet"
    assert any("serviceAccountToken" in source for volume in first["spec"]["volumes"]
               for source in volume.get("projected", {}).get("sources", []))
    api = invocation("api")
    run("systemctl stop manager scheduler")
    for name, previous in leases.items():
        wait(f"now=$({holder(name)}) && test -n \"$now\" && test \"$now\" != '{previous}'", timeout=timeout)
    assert invocation("api") == api
    run(ctl + "scale deployment/probe --replicas=2", rollout)
    items = json.loads(run(pods))["items"]
    assert len(items) == 2 and all(p["spec"]["nodeName"] == worker for p in items)
    assert first["metadata"]["uid"] in [p["metadata"]["uid"] for p in items]

with subtest("Tokens stay valid when the ServiceAccount key is replaced, whichever API server is deployed first"):
    # Pod volumes are mounted only in the kubelet's mount namespace.
    run(ctl + "create serviceaccount reader",
        "cat /proc/$(systemctl show worker -p MainPID --value)/root/var/lib/kubelet/pods/"
        f"{first['metadata']['uid']}/volumes/kubernetes.io~projected/*/token > /run/pod")
    before = tokens("before") + ["pod"]
    assert kid("pod") == kid("before-agent")
    store = invocation("store")
    replicas = ["second-manager", "second-scheduler"]
    controllers = {unit: invocation(unit) for unit in replicas}
    switch("rotated")
    after = tokens("after", kid("before-agent"))
    authenticated(before + after)
    run(ctl + "scale deployment/probe --replicas=3", rollout)
    # An API server that the deployment has not reached yet
    switch()
    authenticated(before + after)
    switch("forced")
    authenticated(tokens("forced", kid("before-agent")))
    authenticated(before + after, "401")
    assert invocation("store") == store
    # The same controllers go on, with new tokens after the forced replacement.
    run(ctl + "scale deployment/probe --replicas=4", rollout)
    assert first["metadata"]["uid"] in [p["metadata"]["uid"] for p in json.loads(run(pods))["items"]]
    assert {unit: invocation(unit) for unit in replicas} == controllers

with subtest("A controller manager and scheduler that start without an API server wait for it"):
    run("systemctl stop api", "systemctl restart --no-block second-manager second-scheduler")
    for unit in replicas:
        wait(f"systemctl show {unit} -p SubState --value | grep -x start-pre", timeout=timeout)
    run("systemctl start api")
    for unit in replicas:
        journal = f"journalctl _SYSTEMD_INVOCATION_ID={invocation(unit)} -o cat"
        wait(f"{journal} | grep -F 'Serving securely'", timeout=timeout)
        machine.fail(f"{journal} | grep -F 'Continuing without authentication configuration'")
        assert run(f"systemctl show {unit} -p NRestarts --value").strip() == "0"
