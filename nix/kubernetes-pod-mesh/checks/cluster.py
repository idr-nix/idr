import json
import re
import shlex
import time
from typing import Any, Callable

JSON = "application/json"
MERGE = "application/merge-patch+json"
STRATEGIC = "application/strategic-merge-patch+json"
IDR = "/apis/idr.io/v1/"


class Cluster:
    """The parties around the binding controller, each with its own API identity:
    kubelets with the worker's part of the mesh, and the worker maintenance that
    replaces Pods through the eviction API."""

    def __init__(self, shell: Callable[[str], str], pki: str, port: int, namespace: str) -> None:
        self.shell = shell
        self.pki = pki
        self.port = port
        self.namespace = namespace
        # The generation of each credential that a Node received.
        self.available: dict[str, dict[str, str]] = {}
        self.pods: dict[str, dict[str, Any]] = {}
        # Pods whose application refuses a credential, by name.
        self.refusing: set[str] = set()
        self.silent: set[str] = set()
        self.turns: list[tuple[str, str]] = []

    def api(self, user: str, method: str, path: str, body: Any = None, kind: str = JSON) -> tuple[int, dict[str, Any]]:
        p = self.pki
        command = (
            f"curl -sS --max-time 20 --cacert {p}/ca.crt --cert {p}/{user}.crt --key {p}/{user}.key"
            f" -X {method} -w '\\n%{{http_code}}' 'https://127.0.0.1:{self.port}{path}'"
        )
        if body is not None:
            command = f"printf %s {shlex.quote(json.dumps(body))} | {command} -H 'Content-Type: {kind}' --data-binary @-"
        while True:
            text, _, code = self.shell(command).rpartition("\n")
            answer = json.loads(text) if text.startswith("{") else {"message": text}
            # A new resource has no storage yet. Evictions mean something else by it.
            if int(code) != 429 or path.endswith("/eviction"):
                return int(code), answer
            time.sleep(1)

    def get(self, path: str) -> dict[str, Any]:
        code, value = self.api("admin", "GET", path)
        assert code == 200, (path, value)
        return value

    def ok(self, user: str, method: str, path: str, body: Any = None, kind: str = JSON) -> dict[str, Any]:
        code, value = self.api(user, method, path, body, kind)
        assert code in (200, 201), (user, method, path, code, value.get("message"))
        return value

    def refused(self, user: str, method: str, path: str, body: Any, message: str, kind: str = JSON) -> None:
        code, value = self.api(user, method, path, body, kind)
        assert code >= 400 and message in value["message"], (message, code, value)

    def address(self, o: dict[str, Any]) -> str:
        group, _, version = o["apiVersion"].rpartition("/")
        base = f"/apis/{group}/{version}" if group else f"/api/{version}"
        meta = o["metadata"]
        if "namespace" in meta:
            base += f"/namespaces/{meta['namespace']}"
        plural = re.sub("y$", "ie", o["kind"].lower()) + "s"
        return f"{base}/{plural}/{meta['name']}"

    def apply(self, *objects: dict[str, Any]) -> None:
        """Bootstrap's part: installs objects with the UIDs of live namespaces."""
        for o in objects:
            uid = o.get("spec", {}).get("namespaceUID") if isinstance(o.get("spec"), dict) else None
            if isinstance(uid, dict):
                o["spec"]["namespaceUID"] = self.get(f"/api/v1/namespaces/{uid['__idrNamespaceUID']}")["metadata"]["uid"]
            deadline = time.monotonic() + 30
            while True:
                code, value = self.api("bootstrap", "PATCH", f"{self.address(o)}?fieldManager=idr-infrastructure&force=true", o, "application/apply-patch+yaml")
                if code in (200, 201):
                    break
                assert time.monotonic() < deadline, (code, value)
                time.sleep(1)

    def binding(self, name: str) -> dict[str, Any]:
        return self.get(f"{IDR}podmeshbindings/{name}")

    def condition(self, name: str, kind: str) -> tuple[str, str, str]:
        for c in self.binding(name).get("status", {}).get("conditions", []):
            if c["type"] == kind:
                return c["status"], c["reason"], c.get("message", "")
        return "", "", ""

    def path(self, plural: str, name: str = "", base: str = "/api/v1") -> str:
        return f"{base}/namespaces/{self.namespace}/{plural}" + (f"/{name}" if name else "")

    def live(self) -> list[dict[str, Any]]:
        return [p for p in self.get(self.path("pods"))["items"] if "deletionTimestamp" not in p["metadata"]]

    # A worker. It keeps what it knows of a Pod by UID, as a restart would
    # find it in the runtime and in the Pod's status.
    def kubelet(self) -> None:
        bindings = {b["metadata"]["uid"]: b for b in self.get(f"{IDR}podmeshbindings")["items"]}
        for pod in self.get(self.path("pods"))["items"]:
            meta = pod["metadata"]
            node = pod["spec"].get("nodeName")
            if node is None:
                continue
            path = self.path("pods", meta["name"])
            if "deletionTimestamp" in meta:
                self.api(node, "DELETE", path, {"apiVersion": "v1", "kind": "DeleteOptions", "gracePeriodSeconds": 0})
                continue
            conditions = [{"type": "Ready", "status": "True"}]
            mark = meta.get("annotations", {}).get("idr.io/pod-mesh", "")
            binding = bindings.get(mark.split("/")[1]) if mark else None
            if binding:
                report = self.mesh(pod, node, binding, mark)
                if report is None:
                    continue
                off = self.pods[meta["uid"]].get("revoked", False)
                if off and any(g["conditionType"] == "idr.io/pod-mesh" for g in pod["spec"].get("readinessGates", [])):
                    conditions[0]["status"] = "False"
                conditions += [
                    {"type": "idr.io/pod-mesh", "status": "False", "reason": "Revoked"} if off else {"type": "idr.io/pod-mesh", "status": "True", "reason": "Ready"},
                    {"type": "idr.io/pod-mesh-state", "status": "True", "reason": "Reported", "message": json.dumps(report, separators=(",", ":"))},
                ]
            known = {c["type"]: (c["status"], c.get("message", "")) for c in pod.get("status", {}).get("conditions", [])}
            if any(known.get(c["type"]) != (c["status"], c.get("message", "")) for c in conditions):
                self.ok(node, "PATCH", path + "/status", {"status": {"phase": "Running", "conditions": conditions}}, STRATEGIC)

    def mesh(self, pod: dict[str, Any], node: str, binding: dict[str, Any], mark: str) -> dict[str, Any] | None:
        name, uid = pod["metadata"]["name"], pod["metadata"]["uid"]
        received = self.available[node]
        status = binding.get("status", {})
        if "approval" not in status:
            return None
        known = self.pods.setdefault(uid, {"credentials": {c: {"started": g, "projected": g, "attempt": "", "result": "Current"} for c, g in received.items()}})
        for credential, state in known["credentials"].items():
            current = received[credential]
            rotation = status.get("rotations", {}).get(credential)
            state["available"] = current
            if state["projected"] == current and state["result"] != "Failed":
                continue
            if rotation is None:
                # Replacement: the file changes, the process does not.
                state["projected"] = current
                continue
            turn = rotation.get("turn")
            if rotation["phase"] == "Paused" and state["result"] == "Failed" and name not in self.refusing:
                state["result"] = "Verified"
                continue
            if rotation["generation"] != current or (rotation["phase"] != "Independent" and (turn is None or turn["podUID"] != uid)):
                if state["result"] != "Failed":
                    state["result"] = "Waiting"
                continue
            if state["result"] == "Failed" and state["attempt"] == rotation["attempt"]:
                continue
            if name in self.silent:
                continue
            if (name, rotation["attempt"]) not in self.turns:
                self.turns.append((name, rotation["attempt"]))
            state.update(projected=current, attempt=rotation["attempt"], result="Failed" if name in self.refusing else "Verified")
        return {
            "version": 1,
            "binding": mark.split("/")[1],
            "revision": mark.split("/")[2],
            "sandbox": "sandbox-" + uid,
            "address": "fd00::1",
            "addressChanged": known.get("moved", False),
            "credentials": {c: {k: v for k, v in s.items()} for c, s in known["credentials"].items()},
        }

    def steady(self) -> bool:
        pods = [p for p in self.live() if p["metadata"]["ownerReferences"][0]["kind"] != "Job"]
        wanted = sum(d["spec"]["replicas"] for d in self.get(self.path("deployments", base="/apis/apps/v1"))["items"])
        return len(pods) == wanted and all(any(c["type"] == "Ready" and c["status"] == "True" for c in p.get("status", {}).get("conditions", [])) for p in pods)

    def maintenance(self) -> None:
        requests = self.get(self.path("podreplacements", base="/apis/idr.io/v1"))["items"]
        pods = {p["metadata"]["uid"]: p for p in self.get(self.path("pods"))["items"]}
        for r in requests:
            path = self.path("podreplacements", r["metadata"]["name"], "/apis/idr.io/v1") + "/status"
            target = r["spec"]["pod"]
            phase = r.get("status", {}).get("phase", "Pending")
            if phase in ("Done", "Refused"):
                continue
            if phase in ("Pending", "Blocked"):
                if target["uid"] not in pods:
                    continue
                # A normal replacement waits for every replica to be Ready.
                if r["spec"]["mode"] == "Replace" and not self.steady():
                    continue
                # Maintenance records what it is about to do.
                if self.api("admin", "PATCH", path, {"status": {"phase": "Evicting"}}, MERGE)[0] == 404:
                    continue
                eviction = {"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": target["name"], "namespace": self.namespace}, "deleteOptions": {"preconditions": {"uid": target["uid"]}}}
                code, answer = self.api("drain", "POST", self.path("pods", target["name"]) + "/eviction", eviction)
                if code == 201:
                    continue
                next = {"phase": "Blocked", "reason": "DisruptionBudget", "message": answer["message"]}
            elif target["uid"] in pods or (r["spec"]["mode"] == "Replace" and not self.steady()):
                # The successor must run before the next disruption.
                continue
            else:
                next = {"phase": "Done"}
            # The requests of a withdrawn binding go with it.
            code, answer = self.api("admin", "PATCH", path, {"status": next}, MERGE)
            assert code in (200, 404), (path, code, answer)

    def until(self, what: str, done: Callable[[], Any], seconds: float = 60) -> Any:
        """Lets the parties act until a condition holds."""
        deadline = time.monotonic() + seconds
        while True:
            self.kubelet()
            self.maintenance()
            result = done()
            if result:
                return result
            if time.monotonic() > deadline:
                states = [(b["metadata"]["name"], b.get("status")) for b in self.get(f"{IDR}podmeshbindings")["items"]]
                raise AssertionError(f"{what}: {json.dumps(states)}")
            time.sleep(0.3)

    def settled(self, name: str, declaration: str | None = None) -> bool:
        b = self.binding(name)
        status = b.get("status", {})
        return (
            status.get("observedGeneration") == b["metadata"]["generation"]
            and (declaration is None or status.get("declaration") == declaration)
            and self.condition(name, "Approved")[0] == "True"
            and self.condition(name, "Settled")[0] == "True"
        )
