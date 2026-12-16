top: {lib, ...}: let
  k = top.idr-lib.kubernetes;
in {
  perSystem = {pkgs, ...}: {
    checks.kubernetes-pki = pkgs.testers.runNixOSTest {
      name = "kubernetes-pki";
      nodes.machine = {config, ...}: let
        leaf = name: {
          cert.path = "/var/lib/pki/${name}.crt";
          certKey.path = "/var/lib/pki/${name}.key";
        };
        signer = name: {
          caCert = "/var/lib/pki/${name}.crt";
          caKey.path = "/var/lib/pki/${name}.key";
        };
        api = {
          server = "https://127.0.0.1:6443";
          tlsServerName = "api.test";
          caFile = "/var/lib/pki/api-ca.crt";
        };
        worker = client: {
          api = api // {client = leaf client;};
          clientCAFile = "/var/lib/pki/admin-ca.crt";
        };
        inventory = address: {
          east.nodeIPs = [address];
          west = {
            nodeIPs = ["192.0.2.11" "2001:db8::11"];
            dnsNames = ["west.internal"];
          };
        };
        original = inventory "192.0.2.10";
        changed = inventory "192.0.2.12";
        enrollment = {
          cluster = "blue";
          namespace = "idr-enrollment";
          configMap = "workers";
          bootstrapNamespace = "idr-node-bootstrap";
        };
        approver = nodes: {
          imports = [top.self.modules.service.kubelet-serving-approver];
          idr.kubelet-serving-approver = {
            inherit nodes;
            users = ["blue:approver"];
            api = api // {client = leaf "approver";};
          };
        };
        list = items:
          builtins.toJSON {
            inherit items;
            apiVersion = "v1";
            kind = "List";
          };
        resources = nodes: users: list (k.servingApproverResources {inherit nodes users;});
        active = config.system.services.old-approver.idr.kubelet-serving-approver;
        fixture = config.fixture;
        controller = k.controller fixture.signers;
        flags = options: lib.mapAttrsToList (name: value: "--${name}=${value}") options;
        handoff = credentials:
          k.worker {
            inherit pkgs credentials;
            kubeconfigPath = "/run/node/kubeconfig";
          };
        automatic = handoff fixture.automatic;
        external = handoff fixture.external;
        enrolled = handoff fixture.enrolled;
        kubelet = inputs: address: name: let
          settings = pkgs.writeText "kubelet.json" (builtins.toJSON (inputs.settings
            // {
              apiVersion = "kubelet.config.k8s.io/v1beta1";
              kind = "KubeletConfiguration";
              cgroupDriver = "systemd";
              containerRuntimeEndpoint = "unix:///run/containerd/containerd.sock";
            }));
        in {
          path = [pkgs.iptables pkgs.util-linux];
          serviceConfig = {
            RuntimeDirectory = "node";
            Delegate = true;
            ExecStart = lib.escapeShellArgs ([
                "${pkgs.kubernetes}/bin/kubelet"
                "--config=${settings}"
                "--hostname-override=${name}"
                "--node-ip=${address}"
                "--cert-dir=/var/lib/${name}-pki"
              ]
              ++ flags inputs.flags);
          };
        };
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd];
        options.fixture = lib.mapAttrs (_: type:
          lib.mkOption {
            inherit type;
            description = "Kubernetes PKI test input.";
          }) {
          signers = k.types.signers;
          automatic = k.types.worker;
          external = k.types.worker;
          enrolled = k.types.worker;
          operator = k.types.api;
          manager = k.types.api;
        };
        config = {
          _module.args.inputs = top.inputs;
          fixture = {
            signers = {
              # With more, as idr.secrets gives an authority and a certificate.
              client = signer "node-ca" // {caBundle = "/unused";};
              serving = signer "serving-ca";
            };
            automatic = worker "seed";
            enrolled = {
              api = api // {tokenFile.path = "/var/lib/pki/bootstrap.token";};
              serving = leaf "serving";
              clientCAFile = "/var/lib/pki/admin-ca.crt";
            };
            external =
              worker "external"
              // {
                mode = "preissued";
                serving = leaf "east" // {certPem.path = "/unused";};
              };
            operator = api // {client = leaf "admin";};
            manager = api // {client = leaf "manager";};
          };
          idr.secrets-used =
            controller.secrets
            ++ k.apiSecrets fixture.operator
            ++ k.apiSecrets fixture.manager
            ++ automatic.secrets
            ++ enrolled.secrets
            ++ external.secrets;
          virtualisation = {
            memorySize = 3072;
            cores = 3;
            containerd = {
              enable = true;
              settings.plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options.SystemdCgroup = true;
            };
          };
          networking.hosts."192.0.2.10" = ["east"];
          environment.systemPackages = [pkgs.openssl pkgs.kubectl pkgs.jq];
          environment.etc = {
            "admin".source = k.kubeconfigFile pkgs fixture.operator;
            "anonymous".source = k.kubeconfigFile pkgs api;
            "seed".source = k.kubeconfigFile pkgs fixture.automatic.api;
            "approver".source = k.kubeconfigFile pkgs active.api;
            "before.json".text = list active.resources;
            "overlap.json".text = resources original ["blue:approver" "blue:next"];
            "rotated.json".text = resources original ["blue:next"];
            "after.json".text = resources changed ["blue:next"];
            "bootstrap".source = k.kubeconfigFile pkgs fixture.enrolled.api;
            "enrollment.json".text = list (k.servingApproverResources {
              inherit enrollment;
              nodes = changed;
              users = ["blue:enrolled"];
            });
            "bindings.json".text = list (k.enrollmentBindings ["east"]);
          };
          system.services = {
            enrollment-approver = {
              imports = [top.self.modules.service.kubelet-serving-approver];
              idr.kubelet-serving-approver = {
                inherit enrollment;
                nodes = changed;
                api = api // {client = leaf "enrolled";};
              };
            };
            old-approver = approver original;
            new-approver = approver changed;
            other-approver = approver changed;
          };
          systemd.services = {
            store = {
              wantedBy = ["multi-user.target"];
              serviceConfig = {
                Type = "notify";
                ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/store";
              };
            };
            api.serviceConfig.ExecStart = lib.escapeShellArgs [
              "${pkgs.kubernetes}/bin/kube-apiserver"
              "--etcd-servers=http://127.0.0.1:2379"
              "--bind-address=127.0.0.1"
              "--advertise-address=192.0.2.10"
              "--service-cluster-ip-range=10.96.0.0/16"
              "--authorization-mode=Node,RBAC"
              "--enable-admission-plugins=NodeRestriction"
              "--client-ca-file=/var/lib/pki/clients.pem"
              "--tls-cert-file=/var/lib/pki/api.crt"
              "--tls-private-key-file=/var/lib/pki/api.key"
              "--service-account-issuer=https://api.test"
              "--service-account-signing-key-file=/var/lib/pki/jwt.key"
              "--service-account-key-file=/var/lib/pki/jwt.pub"
            ];
            signer.serviceConfig.ExecStart = lib.escapeShellArgs ([
                "${pkgs.kubernetes}/bin/kube-controller-manager"
                "--kubeconfig=${k.kubeconfigFile pkgs fixture.manager}"
                "--leader-elect=false"
                "--controllers=csrapproving,csrsigning,root-ca-cert-publisher"
                "--root-ca-file=${fixture.manager.caFile}"
                "--use-service-account-credentials=true"
                "--cluster-signing-duration=150s"
              ]
              ++ flags controller.flags);
            automatic = kubelet automatic "192.0.2.10" "east";
            moved = kubelet automatic "192.0.2.12" "east";
            external = kubelet external "192.0.2.12" "east";
            enrolled = kubelet enrolled "192.0.2.15" "spruce.222222222222.mesh";
          };
        };
      };
      testScript = builtins.readFile ./enrollment.py;
    };
  };
}
