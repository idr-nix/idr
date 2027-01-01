# Pods of a mesh service as its gateways see them: replicas in namespaces that
# the test owns, under the policy that a Kubernetes worker gets. Kubernetes
# itself takes no part.
{
  top,
  pkgs,
  lib,
}: let
  evaluate = import ../kubernetes-pod-mesh/evaluate.nix {inherit top lib;};
in {
  # Of Pod mesh templates: `services`, whose gateway modules the gateways
  # import, and `policies` for the machine's idr.mesh.templates.
  declare = ipv6Prefix: templates: let
    mesh = evaluate pkgs {
      inherit ipv6Prefix templates;
      installer = "bootstrap";
      controllerUser = "pod-mesh";
    };
  in {
    services = lib.mapAttrs (_: template: template.service) mesh.templates;
    policies = lib.mapAttrs (_: template: template.mesh) mesh.worker.templates;
  };

  # For after the mesh fixture's script.
  script = ''
    import hashlib
    import ipaddress

    class Attachment:
        """The test is the trusted caller: it starts the replica's programs, resolves its names and reports its readiness."""

        def __init__(self, machine, template, name):
            self.machine, self.name = machine, name
            self.key = hashlib.sha256(f"{template} {name}".encode()).hexdigest()
            machine.succeed(
                f"ip netns add {name}",
                f"ip -n {name} link set lo up",
                f"idr-mesh ctl attach {template} {self.key} /run/netns/{name} {name}",
            )
            # The view keeps the prefix as it is configured, which tools abbreviate.
            self.address = str(ipaddress.ip_address(self.view(".address")))

        # A value of the replica's view, once it is there.
        def view(self, query):
            return self.machine.wait_until_succeeds(
                f"jq -er '.state | {query}' /run/idr-mesh-attachments/views/{self.key}.json", timeout=60
            ).strip()

        # A copy of the certificates that the replica trusts, as a program reads
        # them once, and its confirmation that they are in use.
        def read_trust(self):
            file = f"/run/idr-mesh-attachments/trust/{self.key}.json"
            self.machine.wait_until_succeeds(f"jq -e '.state.missing == []' {file}", timeout=60)
            trust = json.loads(self.machine.succeed(f"cat {file}"))["state"]
            copy = f"/run/{self.name}-certificates.crt"
            self.machine.succeed(f"cp {trust['directory']}/certs/ca-certificates.crt {copy}")
            self.machine.succeed(f"idr-mesh ctl adopt {self.key} {trust['generation']}")
            return copy

        def peer(self, service):
            return self.view(f'first(.peers[] | select(.service == "{service}" and .weight != null)).address')

        def resolve(self, name):
            return self.peer(self.view(f'.aliases["{name}"]'))

        def inside(self, command):
            return f"ip netns exec {self.name} {command}"

        def start(self, command):
            self.machine.succeed(
                f"systemd-run --unit={self.name} --property=NetworkNamespacePath=/run/netns/{self.name} --property=WorkingDirectory=/tmp {command}"
            )

        def readiness(self, state):
            self.machine.succeed(f"idr-mesh ctl readiness {self.key} {state}")

        # Waits for the session with a workload that has this service as a peer.
        # Both ends can have installed each other several seconds before it: a
        # handshake that came too early is repeated only after five.
        def wait_connected(self, machine, workload):
            machine.wait_until_succeeds(
                self.peers_of(workload, "dump") + f" | awk '$4 == \"{self.address}/128\" && $5 > 0 {{ found = 1 }} END {{ exit !found }}'", timeout=60
            )

        # Waits until the workload accepts nothing from the replica's address.
        def wait_gone(self, machine, workload):
            machine.wait_until_fails(self.peers_of(workload, "allowed-ips") + f" | grep -F {self.address}/128", timeout=60)

        def peers_of(self, workload, field):
            return f"nsenter --net=/run/idr-mesh-netns/{workload}/namespace wg show idr-mesh {field}"

        def detach(self):
            self.machine.succeed(f"idr-mesh ctl detach {self.key}")
            self.machine.fail(f"ip -n {self.name} link show idr-mesh")
  '';
}
