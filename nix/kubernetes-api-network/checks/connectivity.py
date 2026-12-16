import ipaddress
import json
import shlex
from datetime import timedelta

pki = "/run/fixture"
node = "east.bbbbbbbbbbbb.mesh"
inside = "ip netns exec idr-mesh-api "
ctl = inside + "kubectl --kubeconfig=/etc/admin "
timeout = timedelta(seconds=90)
transport = "physical" if physical else "idr-mesh-worker"
peer = r'\{envoy_cluster_name="peer"\}'


def issue(name, subject, san="", ca="ca"):
    usage = "serverAuth -addext subjectAltName=" + san if san else "clientAuth"
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={subject} -keyout {name}.key -out {name}.crt -CA {ca}.crt -CAkey {ca}.key "
        f"-addext basicConstraints=critical,CA:FALSE -addext extendedKeyUsage={usage}"
    )


def api(command):
    return alpha.succeed(ctl + command).strip()


def create(value):
    alpha.succeed(f"echo {shlex.quote(json.dumps(value))} | {ctl}create -f -")


def connect(target, local=False, urls=False):
    # Reproduce kube-apiserver's request, including its unrelated Host header.
    endpoint = "--abstract-unix-socket idr-kubernetes-aaaaaaaaaaaa http://localhost/" if local else "http://[::1]:8131/"
    if urls:
        endpoint = "--abstract-unix-socket idr-kubernetes-aaaaaaaaaaaa-urls http://localhost/"
    command = (f"curl --noproxy '*' -gsS -o /dev/null --max-time 5 -w '%{{http_code}}' "
               f"-X CONNECT --request-target {target} -H 'Host: 127.0.0.1' {endpoint}")
    machine, namespace = (alpha, inside) if local else (beta, "ip netns exec idr-mesh-worker-callbacks ")
    return machine.execute(namespace + command)[1][:3]


def exports(source, *patterns):
    endpoint = endpoints[source]
    machine = alpha if source == "selector" else beta
    scrape = f"ip netns exec telemetry-collector curl -fsS --max-time 5 http://{endpoint['address']}{endpoint['path']}"
    greps = " && ".join(f"grep -E {shlex.quote(pattern)} /run/metrics >&2" for pattern in patterns)
    machine.wait_until_succeeds(f"{scrape} > /run/metrics && {greps}", timeout=timedelta(seconds=60))


start_all()
alpha.wait_for_unit("idr-etcd-rbac-main.service")
alpha.succeed(f"install -d -m711 {pki} && cd {pki} && openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out sa.key && openssl pkey -in sa.key -pubout -out sa.pub")
for ca in ["ca", "front-ca"]:
    alpha.succeed(
        f"cd {pki} && openssl req -x509 -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
        f"-subj /CN={ca} -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -keyout {ca}.key -out {ca}.crt"
    )
issue("api", "api", "IP:127.0.0.1,IP:10.96.0.1,DNS:aaaaaaaaaaaa.mesh,DNS:dddddddddddd.mesh,DNS:kubernetes.default.svc")
issue("admin", "admin/O=system:masters")
issue("caller", "caller")
issue("manager", "system:kube-controller-manager")
issue("front", "front", ca="front-ca")
issue("worker", f"system:node:{node}/O=system:nodes")
issue("serving", "serving", f"DNS:{node}")
issue("agent", "agent")
issue("extension", "extension", "DNS:extension.default.svc")
issue("callback", "url", "DNS:admission.example.test")
if not physical:
    issue("maintenance", "maintenance")
    issue("drain", "drain", "DNS:aaaaaaaaaaaa.mesh")
alpha.succeed(f"cd {pki} && chmod 0440 *.key && systemd-tmpfiles --create --prefix={pki}", "systemctl start api")
alpha.wait_until_succeeds(ctl + "get --raw=/readyz", timeout=timeout)
api("create -f /etc/crds/")
api("create clusterrolebinding callers --clusterrole=system:kubelet-api-admin --user=caller")
api("create clusterrolebinding cilium --clusterrole=cluster-admin --user=agent")
alpha.succeed("systemctl start manager")
archive = alpha.succeed(f"cd {pki} && tar cf - ca.crt worker.* serving.* agent.* | base64 -w0")
beta.succeed(f"install -d -m711 {pki} && echo {archive} | base64 -d | tar xf - -C {pki} && systemd-tmpfiles --create --prefix={pki}")
alpha.wait_until_succeeds(ctl + f"get node {node}", timeout=timeout)
api(f"wait --for=condition=Ready node/{node} --timeout=90s")
gate = "/run/" + beta.succeed("systemctl show -P RuntimeDirectory worker-connect-open").strip()
if not physical:
    with subtest("A deployment that replaces the datapath closes the gateway until the new agent is ready"):
        # Let the drain controller take its turn before scheduling the first Pod.
        uid = api(f"get node {node} -o jsonpath='{{.metadata.uid}}'")
        key = beta.succeed(
            "umask 077 && mkdir /run/worker-keys && cd /run/worker-keys && openssl genpkey -algorithm Ed25519 -out proof && "
            "openssl pkey -in proof -outform DER | tail -c 32 | base64 -w0 | "
            f"""jq -Rs '{{version:1,cluster:"test",nodeName:"{node}",seed:.}}' > owner.json && """
            "openssl pkey -in proof -pubout -outform DER | tail -c 32 | base64 -w0"
        ).strip()
        binding = shlex.quote(json.dumps(dict(version=1, cluster="test", nodeName=node, nodeUID=uid, publicKey=key)))
        api("create -f /etc/drain.json")
        alpha.succeed(f"umask 022 && mkdir {pki}/bindings && echo {binding} > {pki}/bindings/{node}", "systemctl start maintenance")
        beta.succeed(f"echo {binding} > {pki}/binding")
        exports("selector", f"^envoy_cluster_membership_healthy{peer} 1$")
        owner = "/run/idr-cilium/worker-cilium/owner.json"
        old = beta.succeed(f"jq -er .identity {owner}").strip()
        beta.succeed(f"test -f {gate}/{old}.ready", f"ip -n {transport} link show cilium_host",
                     "touch /run/hold-agent",
                     "systemd-run --unit=replace --remain-after-exit /run/booted-system/specialisation/replace/bin/switch-to-configuration test")
        beta.wait_until_succeeds(f"""jq -e '.identity != "{old}"' {owner} && test ! -e {gate}/{old}.ready""", timeout=timeout)
        beta.fail(f"ip -n {transport} link show cilium_host")
        exports("selector", f"^envoy_cluster_membership_healthy{peer} 0$")
        beta.succeed("systemctl show -P ActiveState worker-connect | grep -x inactive",
                     "rm /run/hold-agent", "systemctl start worker-cilium")
        beta.wait_until_succeeds("systemctl show -P SubState replace | grep -x exited", timeout=timeout)
        exports("selector", f"^envoy_cluster_membership_healthy{peer} 1$")

kubelet = ctl + f"get --raw=/api/v1/nodes/{node}/proxy/healthz"
alpha.wait_until_succeeds(kubelet, timeout=timeout)
alpha.wait_until_succeeds(ctl + "get serviceaccount default", timeout=timeout)
api(f"create secret tls extension --cert={pki}/extension.crt --key={pki}/extension.key")
app = r"""
import json, os, ssl, http.server, urllib.request
def probe():
    directory = "/var/run/secrets/kubernetes.io/serviceaccount/"
    ctx = ssl.create_default_context(cafile=directory + "ca.crt")
    token = open(directory + "token").read()
    assert os.environ["KUBERNETES_SERVICE_HOST"] == "10.96.0.1"
    req = urllib.request.Request("https://10.96.0.1/version", headers={"Authorization": "Bearer " + token})
    print(json.load(urllib.request.urlopen(req, context=ctx, timeout=4))["gitVersion"], flush=True)

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, value):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(value).encode())

    def do_GET(self):
        self.reply(dict(kind="APIResourceList", apiVersion="v1", groupVersion="extension.test/v1",
                        resources=[], user=self.headers.get("X-Remote-User")))

    def do_POST(self):
        review = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.reply(dict(kind="AdmissionReview", apiVersion="admission.k8s.io/v1",
                        response=dict(uid=review["request"]["uid"], allowed=False,
                                      status=dict(message="rejected by extension"))))

server = http.server.HTTPServer(("0.0.0.0", 8443), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
"""
create(dict(
    apiVersion="v1", kind="Pod", metadata=dict(name="extension", labels=dict(app="extension")),
    spec=dict(nodeName=node, volumes=[dict(name="tls", secret=dict(secretName="extension"))],
              containers=[dict(name="app", image="local.test/extension:v1", imagePullPolicy="Never",
                               args=["-c", app], volumeMounts=[dict(name="tls", mountPath="/tls")])])
))
api("wait --for=condition=Ready pod/extension --timeout=180s")
pod = json.loads(api("get pod extension -o json"))
assert len(pod["status"]["podIPs"]) == (1 if physical else 2)
probe = ctl + "exec extension -- " + shlex.quote("/proc/1/exe") + " -c " + shlex.quote(app.split("class Handler")[0] + "\nprobe()")
with subtest("A Pod on another VM verifies the Kubernetes Service over TLS"):
    alpha.wait_until_succeeds(probe, timeout=timedelta(seconds=25))
    assert api("get service kubernetes -o jsonpath='{.spec.clusterIP}'") == "10.96.0.1"
    assert api("get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}'") == "10.200.0.1"

with subtest("Pods reach an API server at any address of the advertised range"):
    create(dict(apiVersion="v1", kind="Service", metadata=dict(name="another-api"),
                spec=dict(ports=[dict(name="https", port=443)])))
    create(dict(apiVersion="discovery.k8s.io/v1", kind="EndpointSlice", addressType="IPv4",
                metadata=dict(name="another-api", labels={"kubernetes.io/service-name": "another-api"}),
                ports=[dict(name="https", protocol="TCP", port=6443)],
                endpoints=[dict(addresses=["10.200.0.77"], conditions=dict(ready=True))]))
    another = r"""
import http.client, json, ssl, sys
directory = "/var/run/secrets/kubernetes.io/serviceaccount/"
ctx = ssl.create_default_context(cafile=directory + "ca.crt")
ctx.check_hostname = False
connection = http.client.HTTPSConnection(sys.argv[1], 443, context=ctx, timeout=4)
connection.request("GET", "/version", headers={"Authorization": "Bearer " + open(directory + "token").read()})
print(json.load(connection.getresponse())["gitVersion"], flush=True)
"""
    vip = api("get service another-api -o jsonpath='{.spec.clusterIP}'")
    alpha.wait_until_succeeds(ctl + "exec extension -- /proc/1/exe -c " + shlex.quote(another) + " " + vip,
                              timeout=timedelta(seconds=25))

with subtest("The worker itself reaches the Kubernetes Service"):
    beta.succeed("eval \"$(jq -r '.workers[0].readyCheck | @sh' /etc/idr-kubernetes-drain.json)\"")

if physical:
    with subtest("At the Pods' connection limit the worker can still open a new API connection"):
        # Use the worker's network and hosts file. A host-network Pod reaches
        # the ingress at an advertised address, kubelet uses the gateway name.
        fill = f"""
import socket, ssl
ctx = ssl.create_default_context(cafile="{pki}/ca.crt")
def dial(address):
    return ctx.wrap_socket(socket.create_connection(address, timeout=4), server_hostname="kubernetes.default.svc")
held = [dial(("10.200.0.1", 6443)) for _ in range({limit})]
try:
    dial(("10.200.0.1", 6443))
except (ConnectionError, ssl.SSLError):
    pass
else:
    raise AssertionError("The ingress accepted one connection too many")
dial(("dddddddddddd.mesh", 443)).close()
"""
        beta.succeed("nsenter -t $(systemctl show -P MainPID worker-ingress) -m -n -- python3 -c " + shlex.quote(fill))
        exports("ingress", f"^envoy_cluster_upstream_cx_overflow{peer} [1-9]")
        alpha.wait_until_succeeds(probe, timeout=timedelta(seconds=25))

create(dict(apiVersion="v1", kind="Service", metadata=dict(name="extension"),
            spec=dict(selector=dict(app="extension"), ports=[dict(name="https", port=443, targetPort=8443)])))
ca_bundle = alpha.succeed(f"base64 -w0 {pki}/ca.crt")
service = dict(name="extension", namespace="default", port=443)
with subtest("The API calls an aggregated API and an admission webhook by Service"):
    create(dict(
        apiVersion="apiregistration.k8s.io/v1", kind="APIService", metadata=dict(name="v1.extension.test"),
        spec=dict(group="extension.test", version="v1", groupPriorityMinimum=1000, versionPriority=15,
                  service=service, caBundle=ca_bundle)
    ))
    api("wait --for=condition=Available apiservice/v1.extension.test --timeout=60s")
    assert json.loads(api("get --raw=/apis/extension.test/v1"))["user"] == "admin"
    create(dict(
        apiVersion="admissionregistration.k8s.io/v1", kind="ValidatingWebhookConfiguration",
        metadata=dict(name="extension"),
        webhooks=[dict(name="extension.default.svc", admissionReviewVersions=["v1"], sideEffects="None",
                       clientConfig=dict(service=service, caBundle=ca_bundle),
                       rules=[dict(apiGroups=[""], apiVersions=["v1"], operations=["CREATE"], resources=["configmaps"])],
                       objectSelector=dict(matchLabels=dict(check="true")))]
    ))
    deny = f"""! echo '{{"apiVersion":"v1","kind":"ConfigMap","metadata":{{"name":"blocked","labels":{{"check":"true"}}}}}}' | {ctl}create --dry-run=server -f - >/run/result 2>&1 && grep 'rejected by extension' /run/result"""
    alpha.wait_until_succeeds(deny, timeout=timedelta(seconds=30))

with subtest("A webhook URL uses only its declared mesh gateway and keeps end-to-end TLS"):
    server = ("import socket\n" + app.replace("0.0.0.0", "::")
              .replace("server = http.server.", "http.server.HTTPServer.address_family = socket.AF_INET6\nserver = http.server.")
              .replace("/tls/tls.", pki + "/callback.").replace("rejected by extension", "rejected by URL"))
    alpha.succeed(f"echo {shlex.quote(server)} > /run/url.py",
                  "systemd-run --unit=hook -p NetworkNamespacePath=/run/netns/idr-mesh-forwarder $(command -v python3) /run/url.py")
    target = "admission.example.test"
    create(dict(
        apiVersion="admissionregistration.k8s.io/v1", kind="ValidatingWebhookConfiguration",
        metadata=dict(name="url"),
        webhooks=[dict(name=target, admissionReviewVersions=["v1"], sideEffects="None",
                       clientConfig=dict(url=f"https://{target}/validate", caBundle=ca_bundle),
                       rules=[dict(apiGroups=[""], apiVersions=["v1"], operations=["CREATE"], resources=["configmaps"])],
                       objectSelector=dict(matchLabels=dict(check="url")))]
    ))
    alpha.wait_until_succeeds(deny.replace('"true"', '"url"').replace("by extension", "by URL"), timeout=timeout)
    for blocked in (f"{target}:444", "other.example.test:443", "10.96.0.1:443", f"{node}:10250"):
        assert connect(blocked, local=True, urls=True) == "403", blocked
    assert connect(f"{target}:443", local=True) == "403"

with subtest("The collector gets the metrics of the proxies and of the Cilium agent"):
    exports("ingress", f"^envoy_cluster_upstream_cx_total{peer} [1-9]", f"^envoy_cluster_upstream_cx_rx_bytes_total{peer} [1-9]")
    exports("selector", f"^envoy_cluster_membership_healthy{peer} 1$")
    exports("callbacks", r'^envoy_http_downstream_rq_xx\{envoy_response_code_class="2",envoy_http_conn_manager_prefix="cluster"\} [1-9]',
            r'^envoy_cluster_upstream_cx_connect_ms_count\{envoy_cluster_name="direct"\} [1-9]')
    exports("agent", "^cilium_controllers_failing", r'^cilium_endpoint_regeneration_time_stats_seconds_count\{.*scope="total"')

with subtest("The selector and the worker both reject undeclared targets"):
    vip = api("get service extension -o jsonpath='{.spec.clusterIP}'")
    for local in [False, True]:
        for target in [f"{vip}:8443", "unrelated.invalid:443", f"{node}:10251", "east.aaaaaaaaaaaa.mesh:10250"]:
            assert connect(target, local) == "403", target
        for target in ["192.0.2.1:443", "127.0.0.1:443", pod["status"]["podIP"] + ":443"]:
            assert connect(target, local) == "503", target
    assert connect(f"{node}:10250") == "403"
    exports("selector", r'^envoy_http_downstream_rq_xx\{envoy_response_code_class="4",envoy_http_conn_manager_prefix="cluster"\} [1-9]')

with subtest("Even a Service endpoint cannot redirect the proxy to a host listener"):
    host = "192.168.1.2" if physical else "172.22.0.2"
    router = json.loads(beta.succeed(f"ip -n {transport} -j -4 addr show dev cilium_host"))[0]["addr_info"][0]["local"]
    assert ipaddress.ip_address(router) in ipaddress.ip_network(api(f"get node {node} -o jsonpath='{{.spec.podCIDR}}'"))
    beta.succeed(f"systemd-run -p NetworkNamespacePath=/run/netns/{transport} --unit=trap "
                 f"$(command -v openssl) s_server -www -accept 0.0.0.0:18443 -cert {pki}/serving.crt -key {pki}/serving.key")
    for name, backend in [("outside", host), ("router", router)]:
        create(dict(apiVersion="v1", kind="Service", metadata=dict(name=name),
                    spec=dict(ports=[dict(name="https", port=443)])))
        vip = api(f"get service {name} -o jsonpath='{{.spec.clusterIP}}'")
        create(dict(apiVersion="discovery.k8s.io/v1", kind="EndpointSlice", addressType="IPv4",
                    metadata=dict(name=name, labels={"kubernetes.io/service-name": name}),
                    ports=[dict(name="https", protocol="TCP", port=18443)],
                    endpoints=[dict(addresses=[backend], conditions=dict(ready=True))]))
        beta.wait_until_succeeds(f"systemd-run --wait --collect --slice=system-worker "
                                 f"-p NetworkNamespacePath=/run/netns/{transport} "
                                 f"$(command -v curl) -kfsS --max-time 2 https://{vip}:443/", timeout=timeout)
        assert connect(f"{vip}:443", True) == "503", backend

with subtest("Loss of cluster egress leaves Hostname mTLS and Service ingress intact"):
    beta.succeed("systemctl stop worker-connect")
    alpha.succeed(kubelet, probe)
    alpha.wait_until_fails(ctl + "get --raw=/apis/extension.test/v1", timeout=timeout)
    exports("selector", f"^envoy_cluster_membership_healthy{peer} 0$", f"^envoy_cluster_upstream_cx_none_healthy{peer} [1-9]")
    beta.succeed("systemctl start worker-connect")
    alpha.wait_until_succeeds(deny, timeout=timedelta(seconds=30))
    api("wait --for=condition=Available apiservice/v1.extension.test --timeout=60s")
    assert json.loads(api("get --raw=/apis/extension.test/v1"))["user"] == "admin"

with subtest("After a boot, the callback gateway opens only once the worker's Cilium agent is ready"):
    # As in a deployment that updates Cilium, the datapath still routes.
    beta.succeed("systemctl stop worker-cilium", "systemctl restart worker-connect")
    alpha.wait_until_succeeds(deny, timeout=timedelta(seconds=30))
    beta.succeed("systemctl stop worker-connect worker-connect-open", f"test ! -e {gate}",
                 "systemctl start worker-connect worker-connect-open")
    alpha.wait_until_fails(ctl + "get --raw=/apis/extension.test/v1", timeout=timeout)
    beta.sleep(5)
    assert beta.succeed("systemctl show -P ActiveState worker-connect").strip() == "inactive"
    alpha.fail(ctl + "get --raw=/apis/extension.test/v1")
    beta.succeed("systemctl start worker-cilium")
    beta.wait_until_succeeds("systemctl is-active worker-connect", timeout=120)
    alpha.wait_until_succeeds(deny, timeout=timedelta(seconds=60))
    api("wait --for=condition=Available apiservice/v1.extension.test --timeout=60s")
