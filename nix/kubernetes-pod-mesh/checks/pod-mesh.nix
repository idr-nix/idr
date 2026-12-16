# The binding controller with two replicas on the mesh, against a real
# Kubernetes control plane. The check plays the workers and their maintenance
# with those components' API identities.
top: {lib, ...}: let
  endpoint = "eeeeeeeeeeee";
  replicas = "cccccccccccc";
  pki = "/var/lib/pki";
  leaf = name: {
    cert.path = "${pki}/${name}.crt";
    certKey.path = "${pki}/${name}.key";
  };
  api = name: {
    server = "https://127.0.0.1:6443";
    caFile = "${pki}/ca.crt";
    client = leaf name;
  };
in {
  perSystem = {pkgs, ...}: let
    deployments = import ./fixtures/declaration.nix {
      inherit lib pkgs;
      inherit (top.idr-lib) kubernetesPodMesh;
      mesh = top.self.modules.service.mesh;
    };
    parties = import ./fixtures/parties.nix {inherit lib;};
    kubernetes = program: arguments: {
      after = ["api.service"];
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = 1;
        ExecStart = lib.escapeShellArgs (["${pkgs.kubernetes}/bin/${program}"] ++ arguments);
      };
    };
  in {
    checks.kubernetes-pod-mesh = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = meshFixture.secret "psk";
      deployed = name: {
        system.services.pod-mesh.idr.kubernetes-pod-mesh = {
          declaration = lib.mkForce deployments.${name}.module;
          timeout = lib.mkIf (name == "account2") 4;
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "kubernetes-pod-mesh";
      defaults.system.services.pod-mesh = {
        imports = [top.self.modules.service.kubernetes-pod-mesh];
        idr.mesh = {
          id = replicas;
          peers.${endpoint} = {inherit psk;};
        };
        idr.kubernetes-pod-mesh = {
          api =
            (api "mesh")
            // {
              server = "https://${endpoint}.mesh:6443";
              # The certificate does not have the mesh name.
              tlsServerName = "api.test";
            };
          declaration = deployments.base.module;
        };
      };
      defaults.specialisation = lib.genAttrs ["account2" "account3" "slower" "moved"] (name: {configuration = deployed name;});
      nodes.alpha = {
        virtualisation.memorySize = lib.mkForce 3072;
        environment.systemPackages = [pkgs.openssl pkgs.curl];
        environment.etc =
          lib.genAttrs ["manager" "scheduler"] (name: {source = top.idr-lib.kubernetes.kubeconfigFile pkgs (api name);})
          // {
            "pod-mesh/deployments.json".text = assert deployments.earlier.generations.voice != deployments.base.generations.voice;
              builtins.toJSON (lib.mapAttrs (_: d: removeAttrs d ["module"]) deployments);
            "pod-mesh/parties.json".text = builtins.toJSON parties;
          };
        system.services.reach = {
          imports = [top.self.modules.service.mesh];
          idr.mesh = {
            id = endpoint;
            peers.${replicas} = {
              inherit psk;
              inbound.api = {
                proto = "tcp";
                port = 6443;
              };
            };
          };
          idr.network.links.root.proxies.api = {
            listen = "[::]:6443";
            target = "127.0.0.1:6443";
          };
        };
        systemd.services = {
          db = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "notify";
              ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/kube-etcd --listen-client-urls=http://127.0.0.1:3379 --advertise-client-urls=http://127.0.0.1:3379 --listen-peer-urls=http://127.0.0.1:3380 --initial-advertise-peer-urls=http://127.0.0.1:3380 --initial-cluster=default=http://127.0.0.1:3380";
            };
          };
          api.serviceConfig.ExecStart = lib.escapeShellArgs [
            "${pkgs.kubernetes}/bin/kube-apiserver"
            "--etcd-servers=http://127.0.0.1:3379"
            "--bind-address=127.0.0.1"
            "--advertise-address=192.168.1.1"
            "--service-cluster-ip-range=10.96.0.0/16"
            "--authorization-mode=Node,RBAC"
            "--enable-admission-plugins=NodeRestriction"
            "--client-ca-file=${pki}/ca.crt"
            "--tls-cert-file=${pki}/api.crt"
            "--tls-private-key-file=${pki}/api.key"
            "--service-account-issuer=https://api.test"
            "--service-account-signing-key-file=${pki}/jwt.key"
            "--service-account-key-file=${pki}/jwt.pub"
          ];
          manager = kubernetes "kube-controller-manager" [
            "--kubeconfig=/etc/manager"
            "--leader-elect=false"
            "--use-service-account-credentials"
            "--service-account-private-key-file=${pki}/jwt.key"
            "--root-ca-file=${pki}/ca.crt"
            # The check's Nodes have no kubelet that renews a Lease.
            "--controllers=*,-node-lifecycle-controller"
          ];
          scheduler = kubernetes "kube-scheduler" ["--kubeconfig=/etc/scheduler" "--leader-elect=false"];
        };
      };
      testScript = lib.concatMapStringsSep "\n" builtins.readFile [./cluster.py ./fixture.py ./pod_mesh.py];
    });
  };
}
