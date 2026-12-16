top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    k = top.idr-lib.kubernetes;
    pki = "/run/fixture";
    secret = file: {path = "${pki}/${file}";};
    leaf = name: {
      cert = secret "${name}.crt";
      certKey = secret "${name}.key";
    };
    ip = "192.0.2.10";
    worker = "east.222222222222.mesh";
    api = name: {
      server = "https://${ip}:6443";
      tlsServerName = "api.test";
      caFile = "${pki}/ca.crt";
      client = leaf name;
    };
    manual.systemd.service.wantedBy = lib.mkForce [];
    replica = name: port: {
      imports = [top.self.modules.service.${name} manual];
      idr.${name} =
        {
          inherit port;
          api = api name;
        }
        // (
          if name == "kube-scheduler"
          then {
            settings.profiles = [{schedulerName = "default-scheduler";}];
          }
          else {
            flags = {
              allocate-node-cidrs = true;
              cluster-cidr = "10.61.0.0/16";
              service-cluster-ip-range = "10.96.0.0/16";
            };
          }
        );
    };
    # The authority of ServiceAccount tokens as idr-update-certs keeps it:
    # before its replacement, after it, and after a forced one.
    accounts = file: let
      authority = top.idr-lib.secretFrom "service-accounts" {
        sopsFile = file;
        generate.ca = {};
      };
    in {
      issuers = ["https://api.test"];
      audiences = ["https://api.test"];
      signingKey = authority;
      keyFiles = [authority.certificate.caBundle];
    };
    rotate = file: {
      system.services.api.idr.kube-apiserver.serviceAccount = lib.mkForce (accounts file);
    };
    # Two minor versions back, as after a NixOS release that skips one.
    back = n: "${lib.versions.major pkgs.kubernetes.version}.${toString (lib.toInt (lib.versions.minor pkgs.kubernetes.version) - n)}";
    emulate = modules: {
      system.services = lib.mapAttrs (_: module: {idr.${module}.flags.emulated-version = back 2;}) modules;
    };
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
  in {
    checks.kubernetes-control-plane = pkgs.testers.runNixOSTest {
      name = "kubernetes-control-plane";
      imports = [top.self.modules.nixosTest.sops-key];
      nodes.machine = {config, ...}: let
        server = address: {
          imports = [top.self.modules.service.kube-apiserver];
          systemd.service.unitConfig.ConditionPathExists = "/run/enable-api";
          idr.kube-apiserver = {
            bindAddress = address;
            advertiseAddress = address;
            serviceClusterIPRange = "10.96.0.0/16";
            serving = leaf "api";
            clientCAFile = "${pki}/ca.crt";
            flags = {
              requestheader-client-ca-file = "${pki}/proxy-ca.crt";
              requestheader-allowed-names = "front-proxy";
              requestheader-username-headers = "X-Remote-User";
              requestheader-group-headers = "X-Remote-Group";
              requestheader-extra-headers-prefix = "X-Remote-Extra-";
              proxy-client-cert-file = config.idr.secrets.proxy-cert;
              proxy-client-key-file = config.idr.secrets.proxy-key;
            };
            etcd = {
              servers = ["https://127.0.0.1:2379"];
              caFile = "${pki}/store-ca.crt";
              client = leaf "store-client";
            };
            serviceAccount = accounts ./fixtures/service-accounts.enc.json;
            kubelet = {
              caFile = "${pki}/worker-ca.crt";
              client = leaf "caller";
            };
          };
        };
      in {
        imports = with top.self.modules.nixos; [systemd secrets sops network kubernetes-control-plane containerd kubelet];
        virtualisation = {
          memorySize = 4096;
          cores = 4;
          diskSize = 4096;
        };
        networking.hosts.${ip} = [worker "api.test"];
        networking.interfaces.lo.ipv4.addresses = [
          {
            address = ip;
            prefixLength = 32;
          }
          {
            address = "192.0.2.11";
            prefixLength = 32;
          }
        ];
        environment.systemPackages = [pkgs.openssl pkgs.kubectl pkgs.jq pkgs.containerd];
        environment.etc = {
          "image.tar.gz".source = image;
          "failure.logql".text = config.system.services.api.idr.telemetry.alerts.idr-kubernetes-control-plane-failures.rules.IdrKubernetesControlPlaneFailing.expr;
          "cost.logql".text = config.system.services.api.idr.telemetry.alerts.idr-kubernetes-control-plane-failures.rules.IdrKubernetesAPIVersionCheckSlow.expr;
          "admin".source = k.kubeconfigFile pkgs (api "admin");
          "cni/net.d/10-loopback.conflist".text = builtins.toJSON {
            name = "fixture";
            cniVersion = "1.0.0";
            plugins = [{type = "loopback";}];
          };
        };
        # promtool cannot evaluate a rule on journal messages.
        services.loki = {
          enable = true;
          configuration = {
            common = {
              path_prefix = "/var/lib/loki";
              instance_addr = "127.0.0.1";
              replication_factor = 1;
              ring.kvstore.store = "inmemory";
            };
            storage_config.filesystem.directory = "/var/lib/loki/chunks";
            schema_config.configs = [
              {
                from = "2024-01-01";
                store = "tsdb";
                object_store = "filesystem";
                schema = "v13";
                index = {
                  prefix = "index_";
                  period = "24h";
                };
              }
            ];
          };
        };
        idr.secrets = {
          proxy-cert = secret "proxy.crt";
          proxy-key = secret "proxy.key";
        };
        specialisation = {
          rotated.configuration = rotate ./fixtures/service-accounts-rotated.enc.json;
          forced.configuration = rotate ./fixtures/service-accounts-forced.enc.json;
          # The control plane at the earlier minor version, then all but the
          # API server at the current one.
          behind.configuration = emulate {
            api = "kube-apiserver";
            manager = "kube-controller-manager";
            second-manager = "kube-controller-manager";
            scheduler = "kube-scheduler";
          };
          ahead.configuration = emulate {api = "kube-apiserver";};
          pinned.configuration.system.services.api.idr.kube-apiserver.flags.emulated-version = "kube=${back 0}";
          partial.configuration = {
            system.services.peer = {
              imports = [(server "192.0.2.11") manual];
              idr.kube-apiserver.flags.emulated-version = back 2;
            };
          };
          upgrade.configuration.system.services.peer.imports = [(server "192.0.2.11") manual];
        };
        systemd.services.store.serviceConfig = {
          Type = "notify";
          ExecStart = lib.escapeShellArgs [
            "${pkgs.etcd}/bin/etcd"
            "--data-dir=/var/lib/store"
            "--listen-client-urls=https://127.0.0.1:2379"
            "--advertise-client-urls=https://127.0.0.1:2379"
            "--trusted-ca-file=${pki}/store-ca.crt"
            "--client-cert-auth"
            "--cert-file=${pki}/store.crt"
            "--key-file=${pki}/store.key"
          ];
        };
        system.services = {
          api = server ip;
          manager = replica "kube-controller-manager" 10257;
          second-manager = replica "kube-controller-manager" 11257;
          scheduler = replica "kube-scheduler" 10259;
          second-scheduler = replica "kube-scheduler" 11259;
          runtime = {
            imports = [top.self.modules.service.containerd];
            idr.sharedMounts = config.system.services.worker.idr.kubelet.runtimeMounts;
            idr.containerd = {
              cri.enable = true;
              settings.plugins = {
                "io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
                "io.containerd.cri.v1.runtime".cni = {
                  bin_dirs = ["${pkgs.cni-plugins}/bin"];
                  conf_dir = "/etc/cni/net.d";
                };
              };
            };
          };
          worker = {
            imports = [top.self.modules.service.kubelet manual];
            idr.kubelet = {
              nodeName = worker;
              nodeIPs = [ip];
              credentials = {
                mode = "preissued";
                api = api "worker";
                serving = leaf "worker-server";
                clientCAFile = "${pki}/ca.crt";
              };
              settings = {
                containerRuntimeEndpoint = "unix://${config.system.services.runtime.idr.containerd.paths.socket}";
                enableServer = true;
                nodeStatusUpdateFrequency = "3s";
              };
            };
          };
        };
      };
      testScript = builtins.readFile ./control.py;
    };
  };
}
