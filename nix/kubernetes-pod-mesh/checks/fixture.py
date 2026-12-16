from datetime import timedelta

etcd = "etcdctl --endpoints=https://[::1]:2379 --insecure-skip-tls-verify --user=root:public-test-root "
lease = "/var/lib/idr-mesh/shared/pod-mesh/fdb4-cb46-0ef1-cccccccccccc/leases/controller.json"
patience = timedelta(seconds=90)


class Controller:
    """The two replicas of the binding controller."""

    def start(self, deployment: dict) -> None:
        for machine in (alpha, beta):
            machine.succeed("systemctl start pod-mesh")

    def leader(self):
        for _ in range(60):
            for machine in (alpha, beta):
                if machine.execute(f"jq -e .held {lease}")[0] == 0:
                    return machine
            time.sleep(1)
        raise AssertionError("no replica holds the lease")

    def restart(self) -> None:
        """Another replica takes over, then the first one returns."""
        first = self.leader()
        other = beta if first == alpha else alpha
        first.succeed("systemctl stop pod-mesh")
        other.wait_until_succeeds(f"jq -e .held {lease}", timeout=patience)
        first.succeed("systemctl start pod-mesh")

    def deployment(self, deployment: dict, act: Callable[[], object]) -> None:
        """The active replica waits for what `act` brings about."""
        name = next(n for n, d in deployments.items() if d["id"] == deployment["id"])
        active = self.leader()
        switch = f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test"
        active.succeed(f"systemd-run --unit=deploy --property=RemainAfterExit=yes {switch}")
        # Nothing goes on before `act`, so the deployment has to be waiting.
        waiting = "test $(systemctl show -p SubState --value pod-mesh-deployment) = start"
        active.wait_until_succeeds(waiting, timeout=patience)
        if name == "slower":
            standby = beta if active == alpha else alpha
            standby.succeed(switch, timeout=patience)
            standby.succeed("journalctl --sync && journalctl -u pod-mesh-deployment -o cat | grep 'Only the active replica waits'")
        else:
            time.sleep(5)
        active.succeed(waiting)
        act()
        active.wait_until_succeeds("test $(systemctl show -p SubState --value deploy) != running", timeout=patience)
        active.succeed("test $(systemctl show -p Result --value deploy) = success", "systemctl stop deploy")


with subtest("the control plane starts"):
    start_all()
    for machine in (alpha, beta):
        machine.wait_for_unit("multi-user.target", timeout=timedelta(minutes=5))
        machine.succeed("systemctl stop pod-mesh", "install -d -m 0711 /var/lib/pki")
    alpha.wait_for_unit("idr-etcd-rbac-main")
    alpha.wait_for_unit("db")
    request = "cd /var/lib/pki && openssl req -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 "
    alpha.succeed(request + "-x509 -subj /CN=ca -addext basicConstraints=critical,CA:true -keyout ca.key -out ca.crt")
    for name, subject in {
        "admin": "operator/O=system:masters",
        "bootstrap": "bootstrap/O=system:masters",
        "mesh": "blue:pod-mesh",
        "publisher": "publisher",
        "other": "other",
        "lab": "lab",
        "drain": "blue:drain",
        "east": "system:node:east/O=system:nodes",
        "west": "system:node:west/O=system:nodes",
        "manager": "system:kube-controller-manager",
        "scheduler": "system:kube-scheduler",
        "api": "api",
    }.items():
        usage = "serverAuth -addext subjectAltName=DNS:api.test,IP:127.0.0.1" if name == "api" else "clientAuth"
        alpha.succeed(request + f"-CA ca.crt -CAkey ca.key -subj /CN={subject} -addext extendedKeyUsage={usage} -keyout {name}.key -out {name}.crt")
    alpha.succeed("cd /var/lib/pki && openssl genrsa -out jwt.key 2048 && openssl rsa -in jwt.key -pubout -out jwt.pub && chmod 0440 *.crt mesh.key")
    for path in ("ca.crt", "mesh.crt", "mesh.key"):
        data = alpha.succeed("base64 -w0 /var/lib/pki/" + path).strip()
        beta.succeed(f"echo {data} | base64 -d > /var/lib/pki/{path} && chmod 0440 /var/lib/pki/{path}")
    for machine in (alpha, beta):
        machine.succeed("systemd-tmpfiles --create --prefix=/var/lib/pki")
    alpha.succeed("systemctl start api manager scheduler")
    alpha.wait_until_succeeds("curl -sSf --cacert /var/lib/pki/ca.crt --cert /var/lib/pki/admin.crt --key /var/lib/pki/admin.key https://127.0.0.1:6443/readyz", timeout=patience)

deployments = json.loads(alpha.succeed("cat /etc/pod-mesh/deployments.json"))
cluster = Cluster(alpha.succeed, "/var/lib/pki", 6443, "calls")
cluster.available = {node: {"account": "account-1", "key": "key-1", "token": "uid.7", "trust": "ca-1"} for node in ("east", "west")}
cluster.apply(*json.loads(alpha.succeed("cat /etc/pod-mesh/parties.json")))
controller = Controller()
