top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    inherit (top) self;
    k = top.idr-lib.kubernetes;
    bin = "${pkgs.kubernetes}/bin";
    apiID = "aaaaaaaaaaaa";
    voiceID = "111111111111";
    shopID = "444444444444";
    tlsID = "555555555555";
    endpoint = {
      server = "https://${apiID}.mesh:6443";
      caFile = "/var/lib/pki/ca.crt";
    };
    leaf = name: {
      cert.path = "/var/lib/pki/${name}.crt";
      certKey.path = "/var/lib/pki/${name}.key";
    };
    localAPI =
      endpoint
      // {
        server = "https://127.0.0.1:6443";
        client = leaf "admin";
      };
    # Takes a new credential on SIGHUP, unless it is one it dislikes, and new
    # certificate authorities once nothing holds it back.
    application = pkgs.writeScriptBin "application" ''
      #!${pkgs.busybox}/bin/sh
      export PATH=${pkgs.busybox}/bin
      echo application > /tmp/index.html
      httpd -p '[::]:8080' -h /tmp
      httpd -p '[::]:8081' -h /tmp
      load() {
        grep -q refused /run/turn/turn || cp /run/turn/turn /tmp/active
        cp /run/sip/password /tmp/sip
        if [ -e /run/idr-mesh/certs/ca-certificates.crt ]; then
          while [ -e /tmp/hold ]; do sleep 1; done
          cat /run/idr-mesh/certs/ca-certificates.crt > /tmp/ca.crt
        fi
      }
      trap 'echo hup >> /tmp/signals; load' HUP
      trap 'exit 0' TERM
      touch /tmp/signals
      load
      while :; do sleep 1 & wait; done
    '';
    cluster = pkgs.writeText "Corefile" ''
      .:5353 {
        hosts {
          192.0.2.7 orders.example.test
          fallthrough
        }
        template ANY ANY cluster.local {
          rcode NXDOMAIN
        }
      }
    '';
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      copyToRoot = [pkgs.busybox pkgs.curl application];
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    resolver = pkgs.dockerTools.buildImage {
      name = "local.test/dns";
      tag = "v1";
      config.Entrypoint = ["${pkgs.coredns}/bin/coredns" "-conf" "${cluster}"];
    };
    evaluate = import ../../evaluate.nix {inherit top lib;} pkgs;
    declared = value:
      evaluate {
        ipv6Prefix = "fdb4:cb46:0ef1";
        installer = "bootstrap";
        controllerUser = "pod-mesh";
        templates.voice = {
          declaration = {
            imports = [self.modules.service.mesh];
            idr.mesh = {
              id = voiceID;
              peers = {
                "222222222222" = {
                  psk.path = "/run/mesh-test-secrets/psk";
                  names = ["gateway.example.test" "*.wild.example.test"];
                  inbound =
                    {
                      http = {
                        proto = "tcp";
                        port = 8080;
                      };
                    }
                    // lib.optionalAttrs (value != "first") {
                      extra = {
                        proto = "tcp";
                        port = 8081;
                      };
                    };
                };
                # Nothing ever registers with this ID.
                dddddddddddd = {
                  psk.path = "/run/mesh-test-secrets/psk";
                  names = ["absent.example.test" "absent.wild.example.test"];
                };
              };
            };
          };
          # Kubelet mounts this one.
          credentials.sip = {
            secret = {
              name = "sip";
              key = "password";
            };
            onChange = "reload";
            reload = {
              check = ["${pkgs.busybox}/bin/cmp" "/run/sip/password" "/tmp/sip"];
              timeoutSeconds = 10;
            };
          };
          credentials.turn = {
            source.path = "/run/mesh-test-secrets/${value}";
            generation = builtins.hashString "sha256" value;
            onChange = "reload";
            reload = {
              coordinated = false;
              check = ["${pkgs.busybox}/bin/cmp" "/run/turn/turn" "/tmp/active"];
              timeoutSeconds = 10;
              onFailure = "unready";
            };
          };
        };
        # Its application trusts the authority of a peer.
        templates.shop = {
          restrictedEgress = true;
          declaration = {
            imports = [self.modules.service.mesh];
            idr.mesh = {
              id = shopID;
              peers.${tlsID} = {
                psk.path = "/run/mesh-test-secrets/shop-psk";
                names = ["tls.example.test"];
                trust = ["ca"];
              };
            };
          };
          trust = {
            enable = true;
            onChange = "reload";
            reload = {
              check = ["${pkgs.busybox}/bin/cmp" "/run/idr-mesh/certs/ca-certificates.crt" "/tmp/ca.crt"];
              timeoutSeconds = 120;
            };
          };
        };
        # This pool has no access to the third template's credential.
        templates.other = {
          declaration = {
            imports = [self.modules.service.mesh];
            idr.mesh.id = "333333333333";
          };
          credentials.private = {
            source.path = "/run/mesh-test-secrets/absent";
            generation = "absent";
          };
        };
      };
    offered = ["voice" "shop"];
    generations = lib.mapAttrs (_: t: t.generation) (declared "first").worker.templates;
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.kubernetes-pod-mesh-worker = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
        psk = meshFixture.secret "psk";
      in {
        name = "kubernetes-pod-mesh-worker";
        imports = [(lib.modules.importApply ../../../mesh/checks/fixture.nix {inherit top;})];
        defaults = {
          environment.systemPackages = with pkgs; [openssl kubectl util-linux cri-tools iproute2];
          systemd.tmpfiles.rules =
            map (value: "C /run/mesh-test-secrets/${value} 0440 root root - ${pkgs.writeText value "${value}\n"}") ["first" "second" "refused"]
            ++ ["C /run/mesh-test-secrets/shop-psk 0400 root root - ${pkgs.writeText "shop-psk" meshFixture.psk}"];
        };
        nodes.beta = {
          imports = with self.modules.nixos; [containerd containerd-images kubelet cilium kubernetes-node kubernetes-drain];
          environment.systemPackages = [pkgs.python3];
          environment.etc."request.py".source = ../../../cilium/checks/request.py;
          virtualisation = {
            memorySize = lib.mkForce 6144;
            cores = lib.mkForce 4;
            diskSize = 12288;
            qemu.options = ["-cpu host"];
          };
          boot.kernelModules = ["overlay" "br_netfilter"];
          boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 0;
          idr.network.physical = {
            enable = true;
            extraForwardRules = ''
              iifname "lxc*" ip daddr 10.61.0.0/16 accept
              iifname "cilium_*" ip daddr 10.61.0.0/16 accept
            '';
          };
          system.services.worker = {
            imports = [self.modules.service.kubernetes-node ((declared "first").workerModuleFor offered)];
            idr.mesh = {
              id = "bbbbbbbbbbbb";
              instanceName = "east";
              peers.${apiID} = {
                inherit psk;
                inbound.kubelet = {
                  proto = "tcp";
                  port = 10250;
                };
              };
            };
            idr.kubernetes-node = {
              api = endpoint;
              clientCAFile = endpoint.caFile;
              transport.physical.interface = "eth1";
              serviceProbe = ["${pkgs.coreutils}/bin/true"];
            };
            idr.kubernetes-drain.rolling.enable = false;
            services = {
              containerd.idr.containerd.images."k8s.io" = {
                "local.test/probe:v1" = image;
                "local.test/dns:v1" = resolver;
              };
              kubelet.idr.kubelet = {
                settings.clusterDNS = ["10.96.0.10"];
                credentials = {
                  mode = "preissued";
                  api.client = leaf "worker";
                  serving = leaf "serving";
                };
              };
              cilium.idr.cilium = {
                api.client = leaf "agent";
                settings.install-iptables-rules = true;
              };
            };
          };
          specialisation = lib.genAttrs ["second" "refused"] (value: {
            configuration.system.services.worker.idr.kubernetes-node.podMesh = let
              inherit (declared value) worker;
            in
              lib.mkForce (worker // {templates = lib.getAttrs offered worker.templates;});
          });
        };
        nodes.alpha = {
          virtualisation = {
            memorySize = lib.mkForce 4096;
            cores = lib.mkForce 4;
          };
          environment.etc = {
            crds.source = self.packages.${system}.cilium.crds;
            admin.source = k.kubeconfigFile pkgs localAPI;
          };
          system.services.app.idr.mesh.peers.${voiceID} = {
            inherit psk;
            # The Pod's calls to the gateway.
            inbound.http = {
              proto = "tcp";
              port = 8080;
            };
          };
          systemd.tmpfiles.rules = ["C /run/mesh-test-secrets/tls-ca 0400 root root - ${pkgs.writeText "tls-ca" "public-test-tls-ca"}"];
          # A server with certificates of its service's own authority.
          system.services.tlsd = lib.mkMerge [
            (meshFixture.mkService {
              id = tlsID;
              peers = [];
              body = "tlsd";
            })
            {
              idr.mesh = {
                peers.${shopID} = {
                  psk = meshFixture.secret "shop-psk";
                  inbound.https = {
                    proto = "tcp";
                    port = 8443;
                  };
                };
                tls = {
                  caSecret = meshFixture.secret "tls-ca";
                  certificates.server.names = ["tls.example.test"];
                  # openssl reads its certificate once.
                  onRenew = "restart";
                };
              };
              process.argv = lib.mkForce [
                "${pkgs.openssl}/bin/openssl"
                "s_server"
                "-accept"
                "[::]:8443"
                "-cert"
                "/run/idr-mesh/tls/server.pem"
                "-cert_chain"
                "/run/idr-mesh/tls/server.pem"
                "-key"
                "/run/idr-mesh/tls/server.key"
                "-www"
              ];
            }
          ];
          system.services.api = {
            idr.mesh = {
              id = apiID;
              peers.bbbbbbbbbbbb = {
                inherit psk;
                inbound.api = {
                  proto = "tcp";
                  port = 6443;
                };
              };
            };
            idr.preset.enable = false;
            systemd.service = {
              wantedBy = lib.mkForce [];
              serviceConfig.User = "root";
              # It would wait a minute for the watches of its clients.
              serviceConfig.TimeoutStopSec = 5;
            };
            process.argv = [
              "${bin}/kube-apiserver"
              "--etcd-servers=http://127.0.0.1:2379"
              "--bind-address=::"
              "--advertise-address=10.203.0.1"
              "--service-cluster-ip-range=10.96.0.0/16"
              "--authorization-mode=Node,RBAC"
              "--enable-admission-plugins=NodeRestriction"
              "--disable-admission-plugins=ServiceAccount"
              "--anonymous-auth=false"
              "--client-ca-file=/var/lib/pki/ca.crt"
              "--tls-cert-file=/var/lib/pki/api.crt"
              "--tls-private-key-file=/var/lib/pki/api.key"
              "--service-account-issuer=https://kubernetes.default.svc"
              "--service-account-signing-key-file=/var/lib/pki/sa.key"
              "--service-account-key-file=/var/lib/pki/sa.pub"
              "--kubelet-preferred-address-types=Hostname"
              "--kubelet-certificate-authority=/var/lib/pki/ca.crt"
              "--kubelet-client-certificate=/var/lib/pki/caller.crt"
              "--kubelet-client-key=/var/lib/pki/caller.key"
            ];
            services.store = {
              idr.network.join = "api";
              process.argv = ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/worker-test"];
              systemd.service.serviceConfig = {
                Type = "notify";
                User = "root";
              };
            };
          };
        };
        testScript = {nodes, ...}: let
          certify = ["${self.packages.${system}.idr-pod-mesh}/bin/idr-pod-mesh" "certify"];
        in
          ''
            ${meshFixture.script}
            box = "${pkgs.busybox}/bin/busybox"
            generations = json.loads('${builtins.toJSON generations}')
            voice = "${voiceID}"
            program = "${lib.concatStringsSep " " certify}"
            settings = "${builtins.elemAt nodes.beta.system.services.worker.services.pod-mesh.process.argv 2}"
          ''
          + builtins.readFile ./worker.py;
      });
    };
}
