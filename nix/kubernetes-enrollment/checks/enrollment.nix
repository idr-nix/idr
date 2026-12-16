top: {lib, ...}: let
  k = top.idr-lib.kubernetes;
  agent = "idr:test-agent";
  id = "eeeeeeeeeeee";
  pool = "444444444444";
  api = {
    server = "https://${id}.mesh:6443";
    caFile = "/var/lib/pki/ca.pem";
  };
  local =
    api
    // {
      server = "https://127.0.0.1:6443";
      tlsServerName = "${id}.mesh";
    };
  leaf = name: {
    cert.path = "/var/lib/pki/${name}.crt";
    certKey.path = "/var/lib/pki/${name}.key";
  };
  client = name: local // {client = leaf name;};
in {
  perSystem = {pkgs, ...}: {
    checks.kubernetes-enrollment = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = meshFixture.secret "psk";
      registrar = {
        imports = [top.self.modules.service.kubernetes-registrar];
        idr.mesh = {
          inherit id;
          peers.${pool} = {
            inherit psk;
            inbound = top.idr-lib.portRules (map (port: {
              proto = "tcp";
              inherit port;
            }) [6443 9443]);
          };
        };
        idr.network.links.root.proxies.api = {
          listen = "[::]:6443";
          target = "127.0.0.1:6443";
        };
        idr.kubernetes-registrar = {
          cluster = "blue";
          api = (client "registrar") // {server = "https://[::1]:6443";};
          username = "blue:registrar";
          serving = leaf "listener";
          workers.${pool} = "mesh";
          ipv4Pool = "172.22.0.0/30";
          agentRole = agent;
          # The test replaces them with the workers' generated names.
          retired = ["retired.${pool}.mesh"];
          revoked = ["revoked.${pool}.mesh"];
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "kubernetes-enrollment";
      defaults.imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      defaults.environment.systemPackages = [pkgs.kubectl pkgs.openssl top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-kubernetes-enrollment];
      nodes.alpha = {config, ...}: let
        reg = config.system.services.reg.idr.kubernetes-registrar;
        reader = config.system.services.reader.idr.kubernetes-enrollment-reader;
        signer = name: {
          caCert = "/var/lib/pki/${name}.crt";
          caKey.path = "/var/lib/pki/${name}.key";
        };
        controller = k.controller {
          client = signer "nodes";
          serving = signer "servers";
        };
      in {
        virtualisation.memorySize = lib.mkForce 3584;
        specialisation.withdraw.configuration.idr.etcd.clusters.main.rbac.roles.mesh-beta.meshRegistration =
          lib.mkForce (config.idr.etcd.clusters.main.rbac.roles.mesh-beta.meshRegistration // {epoch = 1;});
        environment.systemPackages = [reg.retirement];
        system.services = {
          reg = registrar;
          other = registrar;
          closed = lib.recursiveUpdate registrar {
            idr.kubernetes-registrar.closedPools = [pool];
            systemd.service.wantedBy = lib.mkForce [];
          };
          legacy = lib.recursiveUpdate registrar {
            idr.kubernetes-registrar = {
              ipv4Pool = null;
              agentRole = "idr:test-legacy";
            };
            systemd.service.wantedBy = lib.mkForce [];
          };
          approve = {
            imports = [top.self.modules.service.kubelet-serving-approver];
            idr.kubelet-serving-approver = {
              api = client "approver";
              inherit (reg) enrollment;
            };
          };
          reader = {
            imports = [top.self.modules.service.kubernetes-enrollment-reader];
            idr.kubernetes-enrollment-reader = {
              cluster = "blue";
              api = client "reader";
              username = "blue:reader";
            };
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          };
        };
        environment.etc = {
          "admin".source = k.kubeconfigFile pkgs (client "admin");
          "read-binding".text = lib.escapeShellArgs reader.bindingCommand;
          "registrar".source = k.kubeconfigFile pkgs (client "registrar");
          "bootstrap".source = reg.bootstrap;
          "closed".source = config.system.services.closed.idr.kubernetes-registrar.bootstrap;
          "legacy".source = config.system.services.legacy.idr.kubernetes-registrar.bootstrap;
          "grants.json".text = builtins.toJSON {
            apiVersion = "v1";
            kind = "List";
            items =
              reader.resources
              ++ k.servingApproverResources {
                inherit (reg) enrollment;
                users = ["blue:approver"];
              };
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
            "--client-ca-file=/var/lib/pki/clients.pem"
            "--tls-cert-file=/var/lib/pki/api.crt"
            "--tls-private-key-file=/var/lib/pki/api.key"
            "--service-account-issuer=https://api.test"
            "--service-account-signing-key-file=/var/lib/pki/jwt.key"
            "--service-account-key-file=/var/lib/pki/jwt.pub"
          ];
          signer.serviceConfig.ExecStart = lib.escapeShellArgs ([
              "${pkgs.kubernetes}/bin/kube-controller-manager"
              "--kubeconfig=${k.kubeconfigFile pkgs (client "manager")}"
              "--leader-elect=false"
              "--controllers=csrapproving,csrsigning"
              "--root-ca-file=${api.caFile}"
              "--use-service-account-credentials=true"
              "--cluster-signing-duration=150s"
            ]
            ++ lib.mapAttrsToList (name: value: "--${name}=${value}") controller.flags);
        };
      };
      nodes.beta = {config, ...}: let
        member = unit: {config, ...}: let
          enrollment = config.idr.kubernetes-enrollment;
        in {
          imports = [top.self.modules.service.kubernetes-enrollment];
          idr.mesh = {
            id = pool;
            instanceName.generate = true;
            peers.${id} = {inherit psk;};
          };
          idr.kubernetes-enrollment = {
            cluster = "blue";
            registrar = api // {server = "https://${id}.mesh:9443";};
            inherit api;
            servingIssuers = "/var/lib/pki/servers.pem";
            identityFile = "/run/${unit}/identity.json";
            transport = "mesh";
            ipv4 = unit != "v6";
            agent = unit == "pool";
          };
          process.argv = [
            (pkgs.writers.writeNu "enroll-${unit}" ''
              let command = open ${pkgs.writers.writeJSON "prepare.json" enrollment.prepare}
              ^($command.0) ...($command | skip 1) | save --force /run/${unit}/staging
              mv --force /run/${unit}/staging /run/${unit}/identity.json
              exec ${pkgs.coreutils}/bin/sleep infinity
            '')
          ];
          systemd.service = {
            wantedBy = lib.mkIf (unit == "v6") (lib.mkForce []);
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              User = "root";
              RuntimeDirectory = unit;
              StateDirectory = "idr-kubernetes-node/${unit}";
              StateDirectoryMode = "0700";
              Restart = "on-failure";
              RestartSec = "3s";
            };
          };
        };
        en = config.system.services.pool.idr.kubernetes-enrollment;
        worker = k.worker {
          inherit pkgs;
          kubeconfigPath = "/run/node/kubeconfig";
          credentials = {
            mode = "automatic";
            api = api // {tokenFile = en.bootstrapToken;};
            inherit (en) serving;
            clientCAFile = api.caFile;
          };
        };
        settings = pkgs.writeText "kubelet.json" (builtins.toJSON (worker.settings
          // {
            apiVersion = "kubelet.config.k8s.io/v1beta1";
            kind = "KubeletConfiguration";
            cgroupDriver = "systemd";
            containerRuntimeEndpoint = "unix:///run/containerd/containerd.sock";
          }));
      in {
        imports = [top.self.modules.nixos.kubernetes-enrollment];
        specialisation.withdraw.configuration.idr.mesh.etcd.main.registrationEpoch = lib.mkForce 1;
        virtualisation = {
          memorySize = lib.mkForce 2048;
          containerd = {
            enable = true;
            settings.plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runc.options.SystemdCgroup = true;
          };
        };
        # Both copies use this same system closure. The driver supplies NIC
        # addresses and fresh disks as a hypervisor would.
        networking.interfaces.eth1 = {
          ipv4.addresses = lib.mkForce [];
          ipv6.addresses = lib.mkForce [];
        };
        idr.mesh.publicAddresses = lib.mkForce [];
        system.services = {
          pool = {
            imports = [(member "pool")];
            # A one-hour token due at 40m15s, replaced at 44m.
            idr.telemetry.alerts.idr-kubernetes-enrollment.tests = let
              sample = metric: values: {
                series = ''idr_kubernetes_enrollment_credential_${metric}_seconds{credential="API tokens",source="pool",machine="beta"}'';
                inherit values;
              };
              expect = eval_time: firing: {
                inherit eval_time;
                alertname = "IdrKubernetesWorkerCredentialExpiring";
                exp_alerts = lib.optional firing {
                  exp_labels = {
                    source = "pool";
                    machine = "beta";
                    credential = "API tokens";
                  };
                  exp_annotations.summary =
                    lib.replaceStrings
                    ["{{ $labels.source }}" "{{ $labels.machine }}" "{{ $value | humanizeDuration }}" "{{ $labels.credential }}"]
                    ["pool" "beta" "17m 15s" "API tokens"]
                    config.system.services.pool.idr.telemetry.alerts.idr-kubernetes-enrollment.rules.IdrKubernetesWorkerCredentialExpiring.annotations.summary;
                };
              };
            in [
              {
                interval = "1m";
                input_series = [(sample "start" "15x43 2640x2") (sample "expiry" "3615x43 6240x2")];
                alert_rule_test = [(expect "42m" false) (expect "43m" true) (expect "44m" false)];
              }
            ];
          };
          v6 = member "v6";
          node = {
            idr.network.join = "pool";
            process.argv = [
              (pkgs.writers.writeNu "test-kubelet" ''
                let identity = open /run/pool/identity.json
                let flags = open ${pkgs.writers.writeJSON "flags.json" (lib.mapAttrsToList (name: value: "--${name}=${value}") worker.flags)}
                exec ${pkgs.kubernetes}/bin/kubelet --config=${settings} --cert-dir=/var/lib/node-pki $"--hostname-override=($identity.nodeName)" $"--node-ip=($identity.nodeIPs | str join ',')" ...$flags
              '')
            ];
            systemd.service = {
              wantedBy = lib.mkForce [];
              path = [pkgs.iptables pkgs.util-linux];
              serviceConfig = {
                User = "root";
                RuntimeDirectory = "node";
                Delegate = true;
              };
            };
          };
        };
        environment.etc = {
          "bootstrap".source = k.kubeconfigFile pkgs (api // {tokenFile = en.bootstrapToken;});
          "agent".source = k.kubeconfigFile pkgs (api // {tokenFile = en.agentToken;});
          "sign".text = lib.escapeShellArgs en.signDrain;
          "prepare".text = lib.escapeShellArgs en.prepare;
        };
      };
      testScript = builtins.readFile ./enrollment.py;
    });
  };
}
