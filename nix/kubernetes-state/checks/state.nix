top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    dir = "/run/fixture";
    openssl = lib.getExe pkgs.openssl;
    req = "${openssl} req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes";
    certificates =
      lib.concatMap (pair: let
        inherit (pair) file subject;
      in [
        "${req} -subj ${subject} -keyout ${dir}/${file}.key -out ${dir}/${file}.csr -addext subjectAltName=DNS:api.test"
        "${openssl} x509 -req -in ${dir}/${file}.csr -CA ${dir}/ca.pem -CAkey ${dir}/ca.key -copy_extensions copy -out ${dir}/${file}.pem"
      ]) [
        {
          file = "api";
          subject = "/CN=api.test";
        }
        {
          file = "admin";
          subject = "/CN=bootstrap/O=system:masters";
        }
        {
          file = "writer";
          subject = "/CN=writer";
        }
        {
          file = "external";
          subject = "/CN=external";
        }
        {
          file = "observer";
          subject = "/CN=observer";
        }
        {
          file = "controllers";
          subject = "/CN=system:kube-controller-manager";
        }
        {
          file = "next";
          subject = "/CN=api.test";
        }
      ];
    secret = file: {
      path = "${dir}/${file}";
      group = "state-fixture";
      restartTarget = "fixture.target";
      reloadTarget = "fixture.target";
    };
    leaf = file: {
      cert = secret "${file}.pem";
      certKey = secret "${file}.key";
    };
    endpoint = {
      server = "https://127.0.0.1:6443";
      tlsServerName = "api.test";
      caFile = "${dir}/ca.pem";
    };
    controllerConfig = top.idr-lib.kubernetes.kubeconfigFile pkgs (endpoint // {client = leaf "controllers";});
    controller = "${pkgs.kubernetes}/bin/kube-controller-manager";
    crd = {
      apiVersion = "apiextensions.k8s.io/v1";
      kind = "CustomResourceDefinition";
      metadata.name = "notes.test.idr";
      spec = {
        group = "test.idr";
        scope = "Namespaced";
        names = {
          kind = "Note";
          plural = "notes";
          singular = "note";
        };
        versions = [
          {
            name = "v1";
            served = true;
            storage = true;
            schema.openAPIV3Schema.type = "object";
          }
        ];
      };
    };
    workload = app: {
      metadata.labels.app = app;
      spec = {
        automountServiceAccountToken = false;
        securityContext = {
          runAsNonRoot = true;
          seccompProfile.type = "RuntimeDefault";
        };
        containers = [
          {
            name = "web";
            image = "local.test/web:1";
            env = lib.optionals (app == "web") [
              {
                name = "RUNTIME_VALUE";
                value = secret "payload";
              }
              # Read only at startup
              {
                name = "CERTIFICATE";
                valueFrom.secretKeyRef = {
                  name = "web";
                  key = "tls.crt";
                };
              }
            ];
            securityContext = {
              allowPrivilegeEscalation = false;
              capabilities.drop = ["ALL"];
            };
          }
        ];
      };
    };
    declaration = updated: {
      name = "orders";
      publisher = "writer";
      bootstrapUser = "bootstrap";
      api = endpoint // {client = leaf "writer";};
      cluster.resources = [crd];
      namespaces.default = {};
      namespaces.shop = {
        retryToken = true;
        publisherRules = [
          {
            apiGroups = ["test.idr"];
            resources = ["notes"];
            verbs = ["create" "get" "patch"];
          }
        ];
        controllers.observer = [
          {
            apiGroups = [""];
            resources = ["configmaps"];
            verbs = ["get"];
            resourceNames = ["settings"];
          }
        ];
        files = [
          (pkgs.writeText "chart.yaml" ''
            apiVersion: v1
            kind: ConfigMap
            metadata:
              name: chart
          '')
        ];
        resources =
          [
            {
              apiVersion = "apps/v1";
              kind = "StatefulSet";
              metadata = {
                name = "canary";
                annotations."idr.io/wave" = "-1";
              };
              spec = {
                replicas = 3;
                selector.matchLabels.app = "canary";
                serviceName = "canary";
                minReadySeconds = 30;
                updateStrategy.rollingUpdate.partition = 1;
                template = workload "canary";
              };
            }
            {
              apiVersion = "v1";
              kind = "ConfigMap";
              metadata.name = "settings";
              data =
                {
                  color =
                    if updated
                    then "green"
                    else "red";
                }
                // lib.optionalAttrs (!updated) {old = "remove";};
            }
            {
              apiVersion = "v1";
              kind = "Secret";
              metadata.name = "web";
              type = "kubernetes.io/tls";
              data = {
                "tls.crt" = secret "live.pem";
                "tls.key" = secret "live.key";
              };
            }
            {
              apiVersion = "test.idr/v1";
              kind = "Note";
              metadata.name = "current";
            }
          ]
          ++ lib.optionals (!updated) [
            {
              apiVersion = "apps/v1";
              kind = "Deployment";
              metadata.name = "web";
              spec = {
                selector.matchLabels.app = "web";
                template = workload "web";
              };
            }
            {
              apiVersion = "autoscaling/v1";
              kind = "HorizontalPodAutoscaler";
              metadata.name = "web";
              spec = {
                scaleTargetRef = {
                  apiVersion = "apps/v1";
                  kind = "Deployment";
                  name = "web";
                };
                minReplicas = 1;
                maxReplicas = 5;
                targetCPUUtilizationPercentage = 60;
              };
            }
            {
              apiVersion = "v1";
              kind = "ConfigMap";
              metadata.name = "obsolete";
            }
            {
              apiVersion = "test.idr/v1";
              kind = "Note";
              metadata.name = "preserved";
            }
            {
              apiVersion = "v1";
              kind = "PersistentVolumeClaim";
              metadata.name = "data";
              spec = {
                accessModes = ["ReadWriteOnce"];
                resources.requests.storage = "1Gi";
              };
            }
          ];
      };
    };
    external = top.idr-lib.kubernetesState pkgs;
    first = external (declaration false);
    waves = [
      {
        apiVersion = "batch/v1";
        kind = "Job";
        metadata = {
          name = "migration";
          annotations."idr.io/wave" = "-3";
        };
        spec = {
          ttlSecondsAfterFinished = 1;
          template = lib.recursiveUpdate (workload "migration") {spec.restartPolicy = "Never";};
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata = {
          name = "agent";
          annotations."idr.io/wave" = "-2";
        };
        spec = {
          selector.matchLabels.app = "agent";
          minReadySeconds = 10;
          template = workload "agent";
        };
      }
      {
        apiVersion = "batch/v1";
        kind = "CronJob";
        metadata.name = "nightly";
        spec = {
          schedule = "0 0 1 1 *";
          jobTemplate.spec.template = lib.recursiveUpdate (workload "nightly") {spec.restartPolicy = "Never";};
        };
      }
    ];
    withWaves = updated:
      lib.recursiveUpdate (declaration updated) {
        wait = true;
        namespaces.shop.resources = waves ++ (declaration updated).namespaces.shop.resources;
      };
    second = external (withWaves true);
    revised = invalid: let
      d = declaration false;
      scope = d.namespaces.shop;
    in
      d
      // {
        namespaces =
          d.namespaces
          // {
            shop =
              scope
              // {
                resources =
                  map (v:
                    if v.metadata.name == "settings"
                    then v // {data.color = "blue";}
                    else v)
                  scope.resources
                  ++ lib.optional invalid {
                    apiVersion = "v1";
                    kind = "ConfigMap";
                    metadata.name = "bad";
                    data.invalid = 42;
                  };
              };
          };
      };
    waiting = external (lib.recursiveUpdate (revised false) {namespaces.shop.writers = ["additional"];}
      // {
        wait = true;
        timeout = 25;
      });
    # Needs bootstrap's part first: a NetworkPolicy is a new kind for the
    # publisher.
    ahead = let
      d = revised false;
    in
      lib.recursiveUpdate d {
        namespaces.shop.resources =
          d.namespaces.shop.resources
          ++ [
            {
              apiVersion = "networking.k8s.io/v1";
              kind = "NetworkPolicy";
              metadata = {
                name = "ahead";
                # Before any other object
                annotations."idr.io/wave" = "-5";
              };
              spec = {
                podSelector = {};
                policyTypes = ["Ingress"];
              };
            }
          ];
      };
    # With wait, the Secret comes before the missing rights.
    secretFirst = external (ahead
      // {
        wait = true;
        namespaces =
          ahead.namespaces
          // {
            shop =
              ahead.namespaces.shop
              // {
                resources = map (v:
                  if v.kind == "Secret"
                  then lib.recursiveUpdate v {metadata.annotations."idr.io/wave" = "-5";}
                  else v)
                ahead.namespaces.shop.resources;
              };
          };
      });
    # A new controller changes the admission policy too.
    early = external (lib.recursiveUpdate ahead {
      timeout = 6;
      namespaces.shop.controllers.auditor = [
        {
          apiGroups = [""];
          resources = ["configmaps"];
          verbs = ["get"];
        }
      ];
    });
    unrelated = {
      system.services.first.idr.kubernetes-state = lib.mkForce {
        wait = true;
        inherit (declaration false) name publisher api cluster;
      };
      systemd.services.unrelated = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };
    };
    withdrawal = lib.recursiveUpdate (declaration true) {
      wait = true;
      timeout = 12;
      namespaces.shop.resources = lib.filter (r: r.kind != "Secret") (declaration true).namespaces.shop.resources;
    };
    withdrawn = external withdrawal;
    # Has time for the whole withdrawal, so that it fails for a blocker and
    # not for its deadline.
    unhurried = external (withdrawal // {timeout = 60;});
    # Passes requests on to the API as the publisher. It lets the API commit
    # the first scale write, then breaks the connection before the publisher
    # reads the response. Later requests pass as usual.
    relay = pkgs.writers.writePython3 "relay" {flakeIgnore = ["E501"];} ''
      import http.client
      import os
      import ssl
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

      upstream = ssl.create_default_context(cafile="${dir}/ca.pem")
      upstream.check_hostname = False
      # The fixture's authority has no key usage.
      upstream.verify_flags &= ~ssl.VERIFY_X509_STRICT
      upstream.load_cert_chain("${dir}/writer.pem", "${dir}/writer.key")


      class Relay(BaseHTTPRequestHandler):
          protocol_version = "HTTP/1.1"

          def relay(self):
              length = int(self.headers.get("Content-Length", 0))
              if "dryRun=All" in self.path and os.path.exists("/run/refuse-preview"):
                  self.rfile.read(length)
                  self.send_error(500)
                  return
              api = http.client.HTTPSConnection("127.0.0.1", 6443, context=upstream)
              api.request(self.command, self.path, self.rfile.read(length), {"Content-Type": self.headers.get("Content-Type", "application/json")})
              answer = api.getresponse()
              body = answer.read()
              api.close()
              if self.path.endswith("/deployments/web/scale") and not os.path.exists("/run/scale.json"):
                  with open("/run/scale.json", "wb") as f:
                      f.write(body)
                  self.close_connection = True
                  return
              self.send_response(answer.status)
              self.send_header("Content-Type", answer.getheader("Content-Type", "application/json"))
              self.send_header("Content-Length", str(len(body)))
              self.end_headers()
              self.wfile.write(body)

          do_GET = do_POST = do_PATCH = do_DELETE = relay


      server = ThreadingHTTPServer(("127.0.0.1", 7444), Relay)
      tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
      tls.load_cert_chain("${dir}/api.pem", "${dir}/api.key")
      server.socket = tls.wrap_socket(server.socket, server_side=True)
      server.serve_forever()
    '';
    relayed =
      endpoint
      // {
        server = "https://127.0.0.1:7444";
        client = leaf "writer";
      };
    # Its receipt is the rollback point for the relay's address.
    beforeLoss = external ((declaration false) // {api = relayed;});
    refused = external ((declaration false)
      // {
        api = relayed;
        timeout = 5;
      });
    lost = external (withdrawal
      // {
        timeout = 60;
        api = relayed;
      });
    pinned = external ((revised false)
      // {
        wait = true;
        timeout = 25;
      });
    # Fails for the readiness of the web Deployment, which has no worker.
    expiring = external ((revised false)
      // {
        wait = true;
        timeout = 10;
      });
    # Suspended Jobs, first with a template that Pod isolation rejects.
    tasks = corrected:
      external {
        name = "tasks";
        publisher = "writer";
        api = endpoint // {client = leaf "writer";};
        timeout = 60;
        namespaces.tasks = {
          # The garbage collector completes each deletion.
          writers = ["bootstrap"];
          resources = map (name: {
            apiVersion = "batch/v1";
            kind = "Job";
            metadata = {inherit name;};
            spec = {
              suspend = true;
              template = lib.recursiveUpdate (workload name) {
                spec = {restartPolicy = "Never";} // lib.optionalAttrs (!corrected) {hostUsers = true;};
              };
            };
          }) ["fresh" "resumed" "started"];
        };
      };
    # Bootstrap withdraws the rights for what the declaration drops: the last
    # object of a kind in a namespace, or the namespace.
    dropping = let
      stage = resources: settings:
        external ({
            name = "drop";
            publisher = "writer";
            api = endpoint // {client = leaf "writer";};
            wait = true;
            namespaces = lib.optionalAttrs (resources != []) {
              drop = {
                writers = ["bootstrap"];
                inherit resources;
              };
            };
          }
          // settings);
      token = {
        apiVersion = "v1";
        kind = "Secret";
        metadata.name = "token";
        data.token = secret "drop-token";
      };
      server = replicas: let
        pod = workload "server";
      in {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata.name = "server";
        spec = {
          inherit replicas;
          selector.matchLabels.app = "server";
          # The publisher supplies an inline value and stamps the template
          # for the Secret the container reads at startup.
          template = lib.recursiveUpdate pod {
            spec.containers = map (c:
              c
              // {
                env = [
                  {
                    name = "RUNTIME_VALUE";
                    value = secret "drop-token";
                  }
                ];
                envFrom = [{secretRef.name = "token";}];
              })
            pod.spec.containers;
          };
        };
      };
    in {
      kept = stage [
        token
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata.name = "note";
        }
        (server 0)
      ] {};
      # Fails for the readiness of the Deployment, which has no worker.
      failing = stage [token (server 1)] {timeout = 5;};
      gone = stage [] {};
    };
    reader = name: secretName: image: let
      pod = workload name;
    in {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {inherit name;};
      spec = {
        selector.matchLabels.app = name;
        template = lib.recursiveUpdate pod {
          spec.containers = map (c:
            c
            // {
              inherit image;
              imagePullPolicy = "Never";
              envFrom = [{secretRef.name = secretName;}];
            })
          pod.spec.containers;
        };
      };
    };
    release = updated: {config, ...}: {
      name = "release";
      publisher = "writer";
      api = endpoint // {client = leaf "writer";};
      wait = true;
      timeout = 25;
      secrets.token.template =
        if updated
        then "two"
        else "one";
      secrets.previous.previousOf = config.secrets.token;
      namespaces.release = {
        writers = ["bootstrap"];
        resources = [
          {
            apiVersion = "v1";
            kind = "Secret";
            metadata.name = "token";
            data.token = config.secrets.token;
          }
          (reader "server" "token" (
            if updated
            then "local.test/web:2"
            else "local.test/web:1"
          ))
        ];
      };
    };
    releaseMachine = updated: {
      system.services = lib.mkForce {
        release = {
          imports = [top.self.modules.service.kubernetes-state];
          idr.mesh.id = "333333333333";
          idr.network.links.root.proxies."6443" = {
            listen = "127.0.0.1:6443";
            target = "127.0.0.1:6443";
          };
          idr.kubernetes-state = release updated;
        };
      };
    };
    public = external {
      publisher = "writer";
      name = "orders";
      inherit (declaration false) bootstrapUser;
      namespaces.shop = {inherit ((declaration false).namespaces.shop) files;};
    };
    setup = ''
      import json
      import shlex
      from datetime import timedelta

      machine.start()
      machine.wait_for_unit("multi-user.target",timeout=timedelta(seconds=120))
      machine.wait_until_succeeds("systemctl show -p ActiveState --value first | grep -x activating",timeout=timedelta(seconds=30))
      machine.succeed("systemctl is-active multi-user.target", "systemd-analyze verify --man=no multi-user.target first.service first-boot.service first-switch.service first-pass.service first-recover.service first-retry.service idr-network-commit.service")
      machine.fail("journalctl -b -g 'ordering cycle' --no-pager | grep -i 'ordering cycle'")
      base = machine.succeed("readlink -f /run/current-system").strip()
    '';
    cluster = ''
      machine.succeed("systemctl start api")
      def cli(user="admin"):
          return (f"kubectl --server=${endpoint.server} --tls-server-name=api.test --certificate-authority=${dir}/ca.pem "
                  f"--client-certificate=${dir}/{user}.pem --client-key=${dir}/{user}.key ")
      k = cli()
      writer = cli("writer")
      other = cli("external")
      external = "XDG_STATE_HOME=/var/lib/publication "
      machine.wait_until_succeeds(k + "get --raw /readyz")
      def read(args):
          return json.loads(machine.succeed(k + "get " + args + " -o json"))
      def settled(unit="first"):
          """Waits for the repair that a deployment runs in the background."""
          machine.wait_until_succeeds(f"test -z \"$(systemctl show -p Job --value {unit}-pass)\" && systemctl show -p ActiveState --value {unit}-pass | grep -Ex 'inactive|failed'")

      boot = "${first.bootstrap}"
      with subtest("bootstrap is scoped, creation cannot adopt an existing namespace"):
          machine.succeed(k + "create ns elsewhere", k + "create -f " + boot + "/new/shop")
          machine.fail(k + "create -f " + boot + "/new/default")
          assert "idr.io/namespace-owner" not in read("ns default")["metadata"].get("annotations", {})
          service = read("service kubernetes -n default")["metadata"]["uid"]
          for controller in ["generic-garbage-collector","deployment-controller","replicaset-controller"]:
              machine.succeed(k + f"create clusterrolebinding {controller} --clusterrole=system:controller:{controller} --user=system:kube-controller-manager")
          machine.succeed(k + "create sa default -n shop",
            "systemctl start controllers",
            k + "create clusterrole state --verb=get,patch,create --resource=customresourcedefinitions.apiextensions.k8s.io",
            k + "create clusterrolebinding state --clusterrole=state --user=writer",
            k + "create role outsider -n shop --verb=create,get,patch,delete --resource=configmaps",
            k + "create rolebinding outsider -n shop --role=outsider --user=external",
            k + "create role outside -n elsewhere --verb=create,get --resource=configmaps",
            k + "create rolebinding outside -n elsewhere --role=outside --user=external",
            other + "create cm manual -n shop")
          machine.succeed(k + "apply --server-side -f " + boot + "/access")
          machine.fail("${lib.getExe first.command} >/tmp/owner-error 2>&1")
          machine.succeed("grep 'Missing exclusive ownership' /tmp/owner-error", k + "get cm manual -n shop",
              k + "annotate namespace default idr.io/namespace-owner=orders",
              "systemd-run --unit=apply-test --remain-after-exit " + base + "/bin/switch-to-configuration test")
          machine.wait_until_succeeds("journalctl -u first | grep 'Admission not confirmed'",timeout=timedelta(seconds=45))
          machine.succeed(k + "get cm manual -n shop", k + "apply --server-side -f " + boot + "/admission")
          machine.wait_for_unit("first.service")
          machine.wait_for_unit("apply-test.service")
          settled()
          machine.succeed(k + "get hpa web -n shop",k + "get cm chart -n shop",cli("observer")+"get cm settings -n shop")
          machine.fail(cli("observer")+"get cm chart -n shop", writer+"get ns elsewhere")
          for permission in ["create rolebindings -n shop","create daemonsets -n shop", "patch namespaces/shop", "list secrets -n elsewhere", "patch validatingadmissionpolicies", "delete validatingadmissionpolicybindings", "create clusterrolebindings", "create serviceaccounts/token -n shop"]:
              machine.fail(writer + "auth can-i " + permission)
          assert read("service kubernetes -n default")["metadata"]["uid"] == service
          machine.fail(writer + "delete service kubernetes -n default --dry-run=server")
          token = dict(apiVersion="v1",kind="Secret",type="kubernetes.io/service-account-token",metadata=dict(name="token",namespace="shop",annotations={"kubernetes.io/service-account.name":"default"}))
          machine.fail("echo " + shlex.quote(json.dumps(token)) + " | " + writer + "create -f -")
      with subtest("admission, drift and controller children"):
          machine.fail(other + "create cm denied -n shop",other + "delete cm settings -n shop",other + "patch cm settings -n shop -p '{\"data\":{\"color\":\"wrong\"}}'")
          # Not the publisher's own, as it was there before.
          machine.succeed(k+"get cm manual -n shop", writer + "auth can-i patch configmaps/undeclared -n shop")
          # A controller that is not admitted reports on an object.
          event = dict(apiVersion="v1",kind="Event",metadata=dict(name="provisioned",namespace="shop"),reason="Provisioned",message="Volume ready",
                       involvedObject=dict(apiVersion="v1",kind="ConfigMap",name="settings",namespace="shop"))
          machine.succeed("echo " + shlex.quote(json.dumps(event)) + " | " + k + "create --as=provisioner --as-group=system:masters -f -")
          # An eviction updates the budget as the API server, and the node
          # controller marks the Pods of a failed worker.
          for user, group in [("system:apiserver", "system:masters"), ("system:serviceaccount:kube-system:node-controller", "system:serviceaccounts:kube-system")]:
              machine.succeed(k + f"annotate cm settings -n shop --dry-run=server --as={user} --as-group={group} --as-group=system:masters checked=true")
          machine.succeed(other + "create cm manual -n elsewhere", writer + "patch cm settings -n shop -p '{\"data\":{\"color\":\"wrong\"}}'")
          machine.succeed("systemctl restart first", "journalctl -u first --invocation=0 | grep 'declaration unchanged'")
          assert read("cm settings -n shop")["data"]["color"] == "wrong"
          machine.succeed(external + "${lib.getExe first.command}")
          assert read("cm settings -n shop")["data"]["color"] == "red"
          machine.succeed(writer + "apply --dry-run=server -R -f ${public.manifests}")
          parent = read("cm settings -n shop")["metadata"]["uid"]
          ref = dict(apiVersion="v1",kind="ConfigMap",name="settings",uid=parent,controller=True)
          def child(name,ref):
              body = dict(apiVersion="v1",kind="ConfigMap",metadata=dict(name=name,namespace="shop",ownerReferences=[ref]))
              machine.succeed("echo " + shlex.quote(json.dumps(body)) + " | " + writer + "create -f -")
          child("child",ref)
          pvc = read("pvc data -n shop")["metadata"]["uid"]
          deployment = read("deployment web -n shop")["metadata"]["uid"]
          machine.wait_until_succeeds(k + "get pods -n shop -l app=web -o json | jq -e '.items | length == 1'")
          rs = read("rs -n shop -l app=web")["items"][0]["metadata"]
          pod = read("pods -n shop -l app=web")["items"][0]["metadata"]
          assert rs["ownerReferences"][0]["uid"] == deployment
          assert pod["ownerReferences"][0]["uid"] == rs["uid"]
      def color(expected):
          """The repair of a deployment runs in the background."""
          machine.wait_until_succeeds(k + "get cm settings -n shop -o jsonpath='{.data.color}' | grep -x " + expected, timeout=timedelta(seconds=30))
      def matches(file):
          return k + "get secret web -n shop -o json | jq -r '.data[\"tls.key\"]' | base64 -d | cmp - ${dir}/" + file + ".key"
    '';
  in {
    checks = lib.mapAttrs (name: testScript:
      pkgs.testers.runNixOSTest {
        inherit name testScript;
        imports = [top.self.modules.nixosTest.kvm-clock];
        nodes.machine = {config, ...}: let
          physical = import ../../network/physical/units.nix {inherit config lib;};
          client = "${pkgs.etcd}/bin/etcdctl";
        in {
          imports = with top.self.modules.nixos; [mesh sops secrets systemd kubernetes-state];
          assertions = let
            units = config.systemd.services;
          in
            lib.optional (units.first-retry.enable or false) {
              assertion = config.idr.deploy.minimumActivationTimeout >= units.first-switch.serviceConfig.TimeoutStartSec + units.first-retry.serviceConfig.TimeoutStartSec;
              message = "Activation must cover both publication and the subsequent deployment announcement.";
            };
          networking.nftables.enable = true;
          networking.useDHCP = false;
          idr.mesh = {
            enable = true;
            publicAddresses = ["192.0.2.10"];
            etcd.main = {
              ipv6Prefix = "fd5a:1c3e:9b27";
              endpoint = "http://127.0.0.1:2379";
              username = "root";
              password.template = "fixture";
            };
          };
          # Separate loopback and storage from the Kubernetes etcd in root.
          systemd.services.mesh-db = physical.service {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "notify";
              StateDirectory = "mesh-db";
              ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/mesh-db";
              ExecStartPost = ["${client} user add root:fixture" "${client} user grant-role root root" "${client} auth enable"];
            };
          };
          _module.args.inputs = top.inputs;
          virtualisation = {
            memorySize = 3072;
            cores = 3;
            writableStore = true;
          };
          specialisation.off.configuration.system.services = lib.mkForce {};
          specialisation.unavailable.configuration.system.services.first.idr.kubernetes-state.timeout = lib.mkForce 6;
          specialisation.broken.configuration.system.services.first.idr.kubernetes-state = lib.mkForce (revised true);
          specialisation.ahead.configuration.system.services.first.idr.kubernetes-state = lib.mkForce ahead;
          specialisation.blue.configuration = {
            system.services.first.idr.kubernetes-state = lib.mkForce (lib.recursiveUpdate (revised false) {
              api.server = "https://127.0.0.1:7443";
              timeout = 20;
            });
            systemd.sockets.new-endpoint = {
              wantedBy = ["sockets.target"];
              listenStreams = ["127.0.0.1:7443"];
            };
            systemd.services.new-endpoint.serviceConfig.ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:6443";
          };
          specialisation.other.configuration = unrelated;
          # The machine has to know a value before a deployment changes it,
          # to keep it as the previous one.
          idr.secrets = {
            token.template = "one";
            previous = {
              previousOf = config.idr.secrets.token;
              # Longer than the deployment that changes the value
              retainFor = 20;
            };
          };
          specialisation.rotated.configuration = {config, ...}: {
            idr.secrets.token.template = lib.mkForce "two";
            system.services.first.idr.kubernetes-state.namespaces.shop.resources = [
              {
                apiVersion = "v1";
                kind = "Secret";
                metadata.name = "rotated";
                data = {inherit (config.idr.secrets) token previous;};
              }
              (reader "rotated" "rotated" "local.test/web:1")
            ];
          };
          specialisation.release.configuration = releaseMachine false;
          specialisation.upgrade.configuration = releaseMachine true;
          environment.systemPackages = [pkgs.kubectl pkgs.jq pkgs.openssl];

          system.services.first = {
            imports = [top.self.modules.service.kubernetes-state];
            idr.mesh.id = "222222222222";
            idr.network.links.root.proxies = lib.genAttrs ["6443" "7443"] (port: {
              listen = "127.0.0.1:${port}";
              target = "127.0.0.1:${port}";
            });
            idr.kubernetes-state = {...}: {
              imports = [(declaration false)];
              api.client = lib.mkForce (leaf "writer");
            };
            systemd.service = {
              requires = ["fixture.service"];
              after = ["fixture.service"];
            };
          };
          systemd.targets.fixture = {};
          users.groups.state-fixture = {};
          systemd.services.fixture = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart =
                [
                  "${pkgs.coreutils}/bin/mkdir -p ${dir}"
                  "${req} -x509 -subj /CN=ca -addext basicConstraints=critical,CA:true -keyout ${dir}/ca.key -out ${dir}/ca.pem"
                ]
                ++ certificates
                ++ ["${openssl} pkey -in ${dir}/api.key -pubout -out ${dir}/jwt.pub"]
                ++ map (ext: "${pkgs.coreutils}/bin/cp ${dir}/api.${ext} ${dir}/live.${ext}") ["pem" "key"]
                ++ [
                  "${openssl} rand -hex -out ${dir}/payload 24"
                  "${pkgs.coreutils}/bin/chgrp state-fixture ${dir}/payload ${dir}/writer.key ${dir}/live.key"
                  "${pkgs.coreutils}/bin/chmod 0440 ${dir}/payload ${dir}/writer.key ${dir}/live.key"
                ];
            };
          };
          systemd.services.db.serviceConfig = {
            ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/etcd";
            StateDirectory = "etcd";
          };
          systemd.services.api = {
            requires = ["db.service" "fixture.service"];
            after = ["db.service" "fixture.service"];
            serviceConfig.ExecStart = lib.concatStringsSep " " [
              "${pkgs.kubernetes}/bin/kube-apiserver"
              "--bind-address=127.0.0.1 --advertise-address=192.0.2.10 --secure-port=6443"
              "--etcd-servers=http://127.0.0.1:2379 --service-cluster-ip-range=10.96.0.0/16"
              "--authorization-mode=RBAC --client-ca-file=${dir}/ca.pem"
              "--tls-cert-file=${dir}/api.pem --tls-private-key-file=${dir}/api.key"
              "--service-account-issuer=https://api.test --service-account-key-file=${dir}/jwt.pub --service-account-signing-key-file=${dir}/api.key"
            ];
          };
          systemd.services.relay.serviceConfig.ExecStart = "${relay}";
          systemd.services.controllers.serviceConfig.ExecStart = "${controller} --bind-address=127.0.0.1 --controllers=garbagecollector,deployment,replicaset --leader-elect=false --kubeconfig=${controllerConfig} --authentication-kubeconfig=${controllerConfig} --authorization-kubeconfig=${controllerConfig}";
        };
      }) {
      # The service
      kubernetes-state =
        setup
        + ''
          with subtest("boot is independent, enabling on an offline running machine waits for failure"):
              machine.succeed(base + "/specialisation/off/bin/switch-to-configuration test")
              machine.fail("systemctl cat first.service")
              machine.fail(base + "/specialisation/unavailable/bin/switch-to-configuration test")
              machine.succeed("systemctl is-failed first", "journalctl -u first --invocation=0 | grep 'Kubernetes apply timed out'",
                              # The API did not answer, so the run is repeated.
                              "systemctl show -p ExecMainStatus --value first | grep -x 75",
                              "systemctl show -p ActiveState --value first-recover | grep -x activating",
                              "grep -x 'idr_kubernetes_state_run_outcome{trigger=\"start\",outcome=\"unavailable\"} 1' /var/lib/first/metrics.prom")
              machine.succeed(base + "/specialisation/off/bin/switch-to-configuration test")
        ''
        + cluster
        + ''
          with subtest("returning to the previous host profile applies its declaration again"):
              base = machine.succeed("readlink -f /run/current-system").strip()
              machine.fail(base + "/specialisation/broken/bin/switch-to-configuration test")
              assert read("cm settings -n shop")["data"]["color"] == "blue"
              machine.succeed(base + "/bin/switch-to-configuration test", "journalctl -u first --invocation=0 | grep 'declaration unchanged'")
              color("red")
          with subtest("every deployment repairs drift, successful A to B to A applies twice"):
              def announced():
                  machine.wait_until_succeeds("test -z \"$(systemctl show -p Job --value first-retry)\"")
                  return read("cm idr-deployment -n shop")["data"]
              def repair_cost(changes):
                  report = machine.succeed("cat /var/lib/first/pass.prom")
                  print(report)
                  values = dict(line.split() for line in report.splitlines() if line and not line.startswith("#"))
                  def metric(key, labels=""):
                      return float(values['idr_kubernetes_state_run_' + key + '{trigger="deployment"' + labels + '}'])
                  assert metric("failed") == 0 and metric("seconds") > 0 and metric("cpu_seconds") > 0
                  assert metric("requests", ',kind="write"') == metric("objects", ',action="changed"') == changes
                  assert metric("objects", ',action="created"') == metric("objects", ',action="removed"') == 0
                  # Each object gets a preview. Leave room for a few conflicts,
                  # but not a second pass over the declaration or its namespaces.
                  declared = metric("objects", ',action="declared"')
                  assert 0 < declared <= metric("requests", ',kind="dry_run"') <= declared + 5
                  assert 0 < metric("requests", ',kind="read"') <= declared + 50
                  return int(values['idr_kubernetes_state_runs_total{run="pass"}'])
              before = announced()
              machine.succeed(writer + "patch cm settings -n shop -p '{\"data\":{\"color\":\"wrong\"}}'", base + "/bin/switch-to-configuration test")
              color("red")
              settled()
              repairs = repair_cost(1)
              after = announced()
              assert after["declaration"] == before["declaration"] and after["token"] != before["token"]
              # A restart, as for a changed secret, is no deployment.
              machine.succeed("systemctl restart first")
              assert announced() == after
              machine.succeed(writer + "patch cm settings -n shop -p '{\"data\":{\"color\":\"wrong\"}}'", "systemctl reload first")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              machine.fail("systemctl is-active new-endpoint")
              machine.succeed("test -e /run/idr-mesh-netns/first/namespace", base + "/specialisation/blue/bin/switch-to-configuration test", "systemctl is-active new-endpoint")
              assert read("cm settings -n shop")["data"]["color"] == "blue"
              machine.succeed(base + "/bin/switch-to-configuration test")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              # The pass that follows leaves the deployment's report alone.
              settled()
              assert repair_cost(0) > repairs
              machine.succeed("grep -x 'idr_kubernetes_state_run_failed{trigger=\"start\"} 0' /var/lib/first/metrics.prom",
                              "grep -x 'idr_kubernetes_state_run_objects{trigger=\"start\",action=\"changed\"} [1-9][0-9]*' /var/lib/first/metrics.prom",
                              "grep -x 'idr_kubernetes_state_run_failed{trigger=\"deployment\"} 0' /var/lib/first/pass.prom",
                              "test /var/lib/first/pass.prom -nt /var/lib/first/metrics.prom")
          with subtest("a deployment that comes before bootstrap's part succeeds and applies it later"):
              def outcome(expected):
                  return "grep -x 'idr_kubernetes_state_run_outcome{trigger=\"start\",outcome=\"" + expected + "\"} 1' /var/lib/first/metrics.prom"
              # A run that misses its rights changes nothing, not even the Secret
              # that it would apply first.
              machine.succeed("cp ${dir}/next.pem ${dir}/live.pem", "cp ${dir}/next.key ${dir}/live.key",
                              external + "${lib.getExe secretFirst.command} >/tmp/secret-first 2>&1 && false || test $? -eq 77",
                              "grep \"Missing the right to create networkpolicies in shop. Waiting for the cluster's bootstrap\" /tmp/secret-first",
                              matches("api"), "cp ${dir}/api.pem ${dir}/live.pem", "cp ${dir}/api.key ${dir}/live.key")
              machine.fail("grep 'Kubernetes object' /tmp/secret-first")
              machine.succeed(base + "/specialisation/ahead/bin/switch-to-configuration test")
              settled()
              # Without the new rights, the run stops before it changes anything,
              # and the repair leaves the declaration to its repetition.
              machine.succeed("systemctl is-active first", outcome("waiting"),
                              "journalctl -u first --invocation=0 | grep \"Missing the right to create networkpolicies in shop. Waiting for the cluster's bootstrap\"",
                              "grep -x 'idr_kubernetes_state_run_outcome{trigger=\"deployment\",outcome=\"skipped\"} 1' /var/lib/first/pass.prom",
                              "systemctl show -p ActiveState --value first-recover | grep -x activating")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              machine.succeed(external + "${lib.getExe early.command} >/tmp/early 2>&1 && false || test $? -eq 77",
                              "grep \"Admission not confirmed in shop. Waiting for the cluster's bootstrap\" /tmp/early")
              machine.succeed(k + "apply --server-side -f ${(external ahead).bootstrap}/access")
              # Repeated 30 seconds after the deployment's run
              machine.wait_until_succeeds("systemctl is-active first && " + outcome("applied"), timeout=timedelta(seconds=60))
              color("blue")
              settled()
              machine.succeed(k + "get networkpolicy ahead -n shop", base + "/bin/switch-to-configuration test")
              color("red")
              settled()
              machine.fail(k + "get networkpolicy ahead -n shop")
          with subtest("the applied secret changes only with a valid pair, and the Pods that read it are replaced"):
              machine.succeed("systemctl reload first")
              def digest(app="web"):
                  return read(f"deployment {app} -n shop")["spec"]["template"]["metadata"]["annotations"]["idr.io/secrets"]
              before = digest()
              generation = read("deployment web -n shop")["metadata"]["generation"]
              # A runner without state computes the same digest as the service.
              machine.succeed("XDG_STATE_HOME=/tmp/runner ${lib.getExe first.command}")
              assert digest() == before and read("deployment web -n shop")["metadata"]["generation"] == generation
              original = read("secret web -n shop")["data"]
              machine.succeed("cp ${dir}/next.pem ${dir}/live.pem")
              machine.fail("systemctl restart first")
              assert read("secret web -n shop")["data"] == original
              machine.succeed("cp ${dir}/next.key ${dir}/live.key", "systemctl restart first")
              for key,ext in [("tls.crt","pem"),("tls.key","key")]:
                  machine.succeed(k + "get secret web -n shop -o json | jq -r '.data[\"" + key + "\"]' | base64 -d | cmp - ${dir}/next." + ext)
              machine.fail("journalctl -u first | grep 'PRIVATE KEY'")
              assert digest() != before
              def rolled_out(app):
                  stamp = digest(app)
                  machine.wait_until_succeeds(k + f"get rs -n shop -l app={app} -o json | jq -e --arg digest " + stamp + " 'any(.items[]; .spec.template.metadata.annotations[\"idr.io/secrets\"] == $digest)'")
                  return stamp
              rolled_out("web")
          with subtest("a deployment that changes a value publishes the one before it as a second key, until its time is up"):
              def rotated(token, previous):
                  return k + "get secret rotated -n shop -o json | jq -e '.data | map_values(@base64d) == {token: \"" + token + "\", previous: \"" + previous + "\"}'"
              machine.succeed(base + "/specialisation/rotated/bin/switch-to-configuration test", rotated("two", "one"))
              retained = rolled_out("rotated")
              # No deployment and no command: the machine restarts the publisher.
              machine.wait_until_succeeds(rotated("two", "two"), timeout=timedelta(seconds=60))
              # That run still applies the objects after the Secret.
              machine.wait_until_succeeds("test -z \"$(systemctl show -p Job --value first)\" && systemctl is-active first")
              settled()
              assert rolled_out("rotated") != retained
          with subtest("a release with a changed credential waits for its images, and restores the previous value if it fails later"):
              release = "${(external (release false)).bootstrap}"
              machine.succeed(k + f"create -f {release}/new/release", k + "create sa default -n release", *(k + f"apply --server-side -f {release}/{part}" for part in ("admission", "access")))
              # Statuses that kubelet would report
              ready = dict(phase="Running", conditions=[dict(type="Ready", status="True")])
              def broken(reason):
                  return dict(containerStatuses=[dict(name="web",image="local.test/web:2",imageID="",ready=False,restartCount=0,state=dict(waiting=dict(reason=reason)))])
              def report(status):
                  """Sets the status of the Pod that is not ready yet."""
                  machine.wait_until_succeeds(k + "get pods -n release -o json | jq -er '.items | map(select(all(.status.conditions[]?; .type != \"Ready\" or .status != \"True\"))) | if length == 1 then .[0].metadata.name else false end' >/tmp/pod", timeout=timedelta(seconds=30))
                  machine.succeed(k + "patch pod $(cat /tmp/pod) -n release --subresource=status --type=merge -p " + shlex.quote(json.dumps(dict(status=status))))
              def ended(outcome):
                  machine.wait_until_succeeds("grep -F 'outcome=\"" + outcome + "\"} 1' /var/lib/release/metrics.prom", timeout=timedelta(seconds=40))
              def published(token, tag):
                  machine.succeed(k + "get secret token -n release -o json | jq -e '.data.token | @base64d == \"" + token + "\"'")
                  assert read("deployment server -n release")["spec"]["template"]["spec"]["containers"][0]["image"] == "local.test/web:" + tag
              def deploy(name, status):
                  machine.succeed(f"systemd-run --unit=deploy-{name} --no-block --service-type=oneshot --remain-after-exit {base}/specialisation/{name}/bin/switch-to-configuration test")
                  report(status)
                  machine.wait_for_unit(f"deploy-{name}.service", timeout=timedelta(seconds=60))
                  settled("release")
              deploy("release", ready)
              ended("applied")
              published("one", "1")
              # The publisher changes both the credential and the image before the worker imports it.
              deploy("upgrade", broken("ErrImageNeverPull"))
              ended("waiting")
              machine.succeed("grep -x one /run/idr-secrets/svc-release--secrets-previous-*")
              published("two", "2")
              # The image arrives, and its program does not start
              report(broken("CrashLoopBackOff"))
              machine.fail("systemctl restart release")
              published("one", "1")
              machine.wait_until_succeeds(k + "get pods -n release -o json | jq -e '.items | length == 1'", timeout=timedelta(seconds=30))
              # The next attempt succeeds
              machine.succeed("systemctl restart --no-block release")
              report(ready)
              ended("applied")
              published("two", "2")
        '';
      # Waiting, rollback and withdrawal, mostly with the command
      kubernetes-state-command =
        setup
        + ''
          # The publisher that failed at boot must not repeat its run.
          machine.succeed(base + "/specialisation/off/bin/switch-to-configuration test")
        ''
        + cluster
        + ''
          def create(body):
              machine.succeed("echo " + shlex.quote(json.dumps(body)) + " | " + k + "create -n shop -f -")
          template = json.loads('${builtins.toJSON (workload "blocker")}')
          template["spec"]["restartPolicy"] = "Never"
          with subtest("ordinary service failures fail the switch even when the mesh publisher succeeds"):
              machine.fail(base + "/specialisation/other/bin/switch-to-configuration test")
              machine.succeed("systemctl is-failed unrelated", "systemctl is-active first",
                              "journalctl -u first --invocation=0 | grep 'resources applied'",
                              "systemctl reset-failed unrelated")
              machine.succeed(base + "/bin/switch-to-configuration test")
              # The repair reads the credential files that the next steps replace.
              settled()
          # Withdrawn on a node that is down: without a kubelet, it never terminates.
          create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="lost",annotations={"idr.io/state":"orders"}),spec=dict(template["spec"],nodeName="gone")))
          machine.succeed(k + "delete pod lost -n shop --grace-period=1 --wait=false")
          with subtest("a server error on every preview fails the run instead of reporting an outage"):
              machine.succeed("systemctl start relay")
              machine.wait_for_open_port(7444)
              machine.succeed("touch /run/refuse-preview", external + "${lib.getExe refused.command} >/tmp/refusal 2>&1 && false || test $? -eq 1",
                              "grep 'Kubernetes 500 at ' /tmp/refusal", "grep 'Kubernetes apply timed out' /tmp/refusal", "rm /run/refuse-preview")
          with subtest("wait failure restores the previous credential bytes from memory"):
              machine.succeed(matches("api"), "cp ${dir}/next.pem ${dir}/live.pem", "cp ${dir}/next.key ${dir}/live.key")
              # The fixture has no running nodes. Supply status on a real object through its status subresource.
              def canary(updated, available=3):
                  generation = read("sts canary -n shop")["metadata"]["generation"]
                  status = dict(observedGeneration=generation, replicas=3, readyReplicas=3, updatedReplicas=updated, availableReplicas=available)
                  machine.succeed(k + "patch sts canary -n shop --subresource=status --type=merge -p " + shlex.quote(json.dumps(dict(status=status))))
              canary(2, available=0)
              machine.succeed(k + "apply --server-side -f ${waiting.bootstrap}/admission", "systemctl kill --signal=KILL api")
              machine.wait_until_succeeds("systemctl is-failed api")
              # A waiting run reads the previous credentials first, and is repeated when the API does not answer.
              machine.succeed("XDG_STATE_HOME=/var/lib/publication ${lib.getExe expiring.command} >/tmp/outage 2>&1 && false || test $? -eq 75",
                              "grep 'Kubernetes apply timed out' /tmp/outage")
              machine.succeed("systemd-run --unit=waiting --setenv=XDG_STATE_HOME=/var/lib/publication ${lib.getExe waiting.command}")
              machine.wait_until_succeeds("journalctl -u waiting | grep 'transport failure .*: Connection refused'",timeout=timedelta(seconds=12))
              machine.succeed("systemctl start api")
              machine.wait_until_succeeds("journalctl -u waiting | grep 'Waiting for readiness of StatefulSet/canary'",timeout=timedelta(seconds=35))
              machine.succeed(matches("api"))
              canary(2)
              machine.wait_until_succeeds(matches("next"), timeout=timedelta(seconds=22))
              machine.wait_until_succeeds("systemctl is-failed waiting",timeout=timedelta(seconds=65))
              machine.succeed("journalctl -u waiting | grep 'Waiting for readiness'",
                              "journalctl -u waiting | grep 'Previous Kubernetes objects reapplied'",
                              "journalctl -u waiting | grep 'Kubernetes apply timed out'", matches("api"))
              assert read("cm settings -n shop")["data"]["color"] == "red"
              machine.fail("grep -F \"$(base64 -w0 ${dir}/api.key)\" /var/lib/publication/idr-kubernetes-state/orders/applied.json")
          with subtest("a divergent live credential blocks wait, an explicit apply reads current files"):
              machine.succeed(writer + "create secret tls web -n shop --cert=${dir}/next.pem --key=${dir}/next.key --dry-run=client -o json | jq '{data}' | " + writer + "patch secret web -n shop --type=merge --patch-file=/dev/stdin", matches("next"))
              machine.fail(external + "${lib.getExe waiting.command} >/tmp/unsafe 2>&1")
              machine.succeed("grep 'Cannot verify the previous credentials' /tmp/unsafe")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              machine.succeed(k + "apply --server-side -f " + boot + "/admission", writer + "delete secret web -n shop", external + "${lib.getExe first.command}", matches("next"),
                              "cp ${dir}/api.pem ${dir}/live.pem", "cp ${dir}/api.key ${dir}/live.key")
          with subtest("a replacement between preflight and apply is never overwritten"):
              def start_release(unit):
                  machine.succeed(f"systemd-run --unit={unit} --setenv=XDG_STATE_HOME=/var/lib/publication ${lib.getExe pinned.command}")
              def replace(unit, cert):
                  canary(1)
                  start_release(unit)
                  machine.wait_until_succeeds(f"journalctl -u {unit} | grep 'Waiting for readiness of StatefulSet/canary'", timeout=timedelta(seconds=20))
                  old_uid = read("secret web -n shop")["metadata"]["uid"]
                  machine.succeed(writer + "delete secret web -n shop",
                                  writer + f"create secret tls web -n shop --cert=${dir}/{cert}.pem --key=${dir}/{cert}.key",
                                  writer + "annotate secret web -n shop idr.io/state=orders")
                  replacement = read("secret web -n shop")["metadata"]
                  assert replacement["uid"] != old_uid
                  canary(2)
                  machine.wait_until_succeeds(f"systemctl is-failed {unit}",timeout=timedelta(seconds=40))
                  machine.succeed(f"journalctl -u {unit} | grep 'Object identity changed at /api/v1/namespaces/shop/secrets/web'", matches(cert))
                  assert read("secret web -n shop")["metadata"]["resourceVersion"] == replacement["resourceVersion"]
              replace("pinned", "next")
              machine.succeed(external + "${lib.getExe first.command}",matches("api"))
              # Lose the previous value after an interrupted write. The next
              # run cannot roll back, but still has the UID in its receipt.
              machine.succeed("cp ${dir}/next.pem ${dir}/live.pem", "cp ${dir}/next.key ${dir}/live.key")
              start_release("unfinished")
              machine.wait_until_succeeds(matches("next"), timeout=timedelta(seconds=20))
              machine.succeed("systemctl kill --signal=KILL unfinished")
              machine.wait_until_succeeds("systemctl is-failed unfinished")
              replace("without-backup", "api")
              machine.succeed("journalctl -u without-backup | grep 'This run cannot roll back'",
                              "cp ${dir}/api.pem ${dir}/live.pem", "cp ${dir}/api.key ${dir}/live.key", external + "${lib.getExe first.command}", matches("api"))
          with subtest("a stalled drain leaves the previous Secret available for recovery"):
              web = read("secret web -n shop")["metadata"]["uid"]
              machine.succeed(k + "scale deployment web -n shop --replicas=3")
              # Pods of the earlier template may stay beside them: no kubelet makes them ready.
              machine.wait_until_succeeds(k + "get pods -n shop -l app=web -o json | jq -e '.items | length >= 3'", timeout=timedelta(seconds=60))
              machine.succeed("systemctl stop controllers",
                  "systemd-run --unit=stalled --setenv=XDG_STATE_HOME=/var/lib/publication ${lib.getExe withdrawn.command}")
              machine.wait_until_succeeds(k + "get deployment web -n shop -o json | jq -e '.spec.replicas == 0'",timeout=timedelta(seconds=10))
              machine.wait_until_succeeds("systemctl is-failed stalled",timeout=timedelta(seconds=30))
              machine.succeed("journalctl -u stalled >/tmp/drain")
              machine.succeed("grep 'Previous Kubernetes objects reapplied' /tmp/drain")
              retained = read("secret web -n shop")["metadata"]
              assert retained["uid"] == web and "deletionTimestamp" not in retained
              live = read("deployment web -n shop --show-managed-fields")
              assert live["spec"]["replicas"] == 3 and live["metadata"]["uid"] == deployment
              assert all("f:replicas" not in m["fieldsV1"].get("f:spec", {}) for m in live["metadata"]["managedFields"] if m["manager"] == "orders")
          with subtest("lost response after a committed scale to zero"):
              machine.succeed(external + "${lib.getExe beforeLoss.command}")
              # The rollback reached the API, but the run is repeated as one that the API did not answer.
              machine.succeed(external + "${lib.getExe lost.command} >/tmp/lost 2>&1 && false || test $? -eq 75")
              machine.succeed("grep 'Unknown result of Patch' /tmp/lost", "grep 'Previous Kubernetes objects reapplied' /tmp/lost")
              scale = json.loads(machine.succeed("cat /run/scale.json"))
              # autoscaling/v1 omits replicas at its default of zero.
              assert scale["kind"] == "Scale" and scale["metadata"]["uid"] == deployment and scale["spec"].get("replicas", 0) == 0
              live = read("deployment web -n shop")
              assert live["metadata"]["uid"] == deployment and live["spec"]["replicas"] == 3
          with subtest("do not complete an orphan deletion while the garbage collector is stopped"):
              # As if an earlier declaration had created it
              machine.succeed(writer+"create cm pending -n shop", writer+"annotate cm pending -n shop idr.io/state=orders")
              def cleanup(unit):
                  machine.succeed(f"systemd-run --unit={unit} --setenv=XDG_STATE_HOME=/var/lib/publication ${lib.getExe first.command}")
                  machine.wait_until_succeeds(f"journalctl -u {unit} | grep 'Waiting for retirement of /api/v1/namespaces/shop/configmaps/pending'",timeout=timedelta(seconds=45))
              cleanup("interrupted")
              machine.succeed("systemctl stop interrupted", k+"get cm pending -n shop -o json | jq -e '.metadata.deletionTimestamp != null'")
              cleanup("cleanup")
              machine.succeed("systemctl is-active cleanup", "systemctl start controllers")
              machine.wait_until_fails(k+"get cm pending -n shop",timeout=timedelta(seconds=45))
              machine.wait_until_fails("systemctl is-active cleanup")
              machine.fail("systemctl is-failed cleanup")
          with subtest("a later running Job cannot strand a credential-bearing Deployment"):
              create(dict(apiVersion="batch/v1",kind="Job",metadata=dict(name="blocker",annotations={"idr.io/state":"orders"}),spec=dict(template=template)))
              job = read("job blocker -n shop")
              owner = dict(apiVersion="batch/v1",kind="Job",name="blocker",uid=job["metadata"]["uid"],controller=True)
              create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="blocked",ownerReferences=[owner]),spec=template["spec"]))
              def serving():
                  live = read("deployment web -n shop")
                  assert live["metadata"]["uid"] == deployment and live["spec"]["replicas"] == 3
                  return live["metadata"]["generation"], {p["metadata"]["uid"] for p in read("pods -n shop -l app=web")["items"]}
              # The rollouts stay unfinished without a kubelet, so Pods of two templates remain.
              machine.wait_until_succeeds(k + "get deployment web -n shop -o json | jq -e '.status.observedGeneration == .metadata.generation and .status.replicas >= 3'", timeout=timedelta(seconds=60))
              before = serving()
              machine.fail(external + "${lib.getExe unhurried.command} >/tmp/blocked 2>&1")
              machine.succeed("grep 'Job blocker is running' /tmp/blocked", "grep 'Previous Kubernetes objects reapplied' /tmp/blocked")
              # The refusal came before any application had to stop.
              assert serving() == before
              machine.succeed(k+"delete job blocker -n shop --cascade=foreground")
              assert serving() == before
          with subtest("a rollout that waits for images on its workers stays and is repeated"):
              canary(1)
              owner = dict(apiVersion="apps/v1",kind="StatefulSet",name="canary",uid=read("sts canary -n shop")["metadata"]["uid"],controller=True)
              create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="canary-2",ownerReferences=[owner]),spec=template["spec"]))
              # As kubelet reports a Pod whose image its worker has not imported
              missing = dict(name="web",image="local.test/web:1",imageID="",ready=False,restartCount=0,state=dict(waiting=dict(reason="ErrImageNeverPull")))
              machine.succeed(k + "patch pod canary-2 -n shop --subresource=status --type=merge -p " + shlex.quote(json.dumps(dict(status=dict(containerStatuses=[missing])))))
              # A Pod that has ended waits for nothing
              create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="canary-evicted",ownerReferences=[owner]),spec=template["spec"]))
              machine.succeed(k + "patch pod canary-evicted -n shop --subresource=status --type=merge -p " + shlex.quote(json.dumps(dict(status=dict(phase="Failed",reason="Evicted")))))
              machine.succeed(external + "${lib.getExe pinned.command} >/tmp/importing 2>&1 && false || test $? -eq 77",
                              "grep 'Pods of StatefulSet/canary wait for images' /tmp/importing")
              machine.fail("grep 'Attempting the last successful' /tmp/importing")
              machine.succeed(k + "delete pod canary-2 canary-evicted -n shop")
              canary(2)
          with subtest("a successful withdrawal preserves storage and foreign dependents"):
              dependency = dict(apiVersion="apps/v1",kind="Deployment",name="web",uid=deployment)
              for dependent in ["pvc data", "note preserved"]:
                  machine.succeed(writer + f"patch {dependent} -n shop --type=merge -p " + shlex.quote(json.dumps({"metadata":{"ownerReferences":[dependency]}})))
              machine.succeed(k + "apply --server-side -f ${(external (withWaves false)).bootstrap}/access",
                              "systemd-run --unit=waves --no-block --service-type=oneshot --remain-after-exit --setenv=XDG_STATE_HOME=/var/lib/publication ${lib.getExe second.command}")
              def wave(resource):
                  machine.wait_until_succeeds("journalctl -u waves | grep 'Waiting for readiness of " + resource + "'",timeout=timedelta(seconds=35))
              def status(resource, fields):
                  machine.succeed(k + "patch " + resource + " -n shop --subresource=status --type=merge -p " + shlex.quote(json.dumps({"status":fields})))
              wave("Job/migration")
              stamp = read("job migration -n shop")["metadata"]["creationTimestamp"]
              status("job migration",dict(succeeded=1,startTime=stamp,completionTime=stamp,
                     conditions=[dict(type=t,status="True") for t in ["SuccessCriteriaMet","Complete"]]))
              wave("DaemonSet/agent")
              generation = read("ds agent -n shop")["metadata"]["generation"]
              status("ds agent",dict(observedGeneration=generation,desiredNumberScheduled=1,currentNumberScheduled=1,updatedNumberScheduled=1,numberReady=1,numberAvailable=0))
              machine.succeed("sleep 2; systemctl show -p ActiveState --value waves | grep -x activating")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              status("ds agent",dict(numberAvailable=1))
              machine.wait_for_unit("waves.service",timeout=timedelta(seconds=55))
              # What the controllers that do not run here would have created
              def child(kind, name, parent, **body):
                  owner = dict(apiVersion=parent["apiVersion"],kind=parent["kind"],name=parent["metadata"]["name"],uid=parent["metadata"]["uid"],controller=True)
                  create(dict(apiVersion="v1" if kind == "Pod" else "batch/v1",kind=kind,metadata=dict(name=name,ownerReferences=[owner]),**body))
                  return read(f"{kind.lower()} {name} -n shop")
              child("Pod", "migration-1", read("job migration -n shop"), spec=template["spec"])
              child("Pod", "agent-1", read("ds agent -n shop"), spec=template["spec"])
              run = child("Job", "nightly-1", read("cronjob nightly -n shop"), spec=dict(template=template))
              child("Pod", "nightly-1", run, spec=template["spec"])
              stamp = run["metadata"]["creationTimestamp"]
              status("job nightly-1",dict(succeeded=1,startTime=stamp,completionTime=stamp,
                     conditions=[dict(type=t,status="True") for t in ["SuccessCriteriaMet","Complete"]]))
              machine.fail(k + "get cm obsolete -n shop", k + "get deployment web -n shop")
              assert read("pods -n shop -l app=web")["items"] == []
              assert all(item["spec"]["replicas"] == 0 for item in read("rs -n shop -l app=web")["items"])
              assert not read("note preserved -n shop")["metadata"].get("ownerReferences")
              assert read("cm settings -n shop")["data"] == {"color":"green"}
              remaining = read("pvc data -n shop")["metadata"]
              assert remaining["uid"] == pvc and "deletionTimestamp" not in remaining
              assert not remaining.get("ownerReferences")
              machine.succeed(k + "get role idr-state-orders.shop -n shop", k + "get rolebinding idr-state-orders.shop -n shop")
              machine.succeed(k + "get note preserved -n shop",k + "get cm child -n shop",other + "get cm manual -n elsewhere")
          with subtest("an unchanged host restart leaves the explicit change in place, a withdrawal takes children along"):
              machine.succeed("systemctl restart first")
              assert read("cm settings -n shop")["data"]["color"] == "green"
              machine.succeed(external + "${lib.getExe first.command}")
              assert read("cm settings -n shop")["data"]["color"] == "red"
              machine.fail(k + "get job migration -n shop", k + "get ds agent -n shop", k + "get cronjob nightly -n shop")
              # The publisher does not wait for the children.
              for gone in ("pod migration-1", "pod agent-1", "job nightly-1", "pod nightly-1"):
                  machine.wait_until_fails(k + f"get {gone} -n shop", timeout=timedelta(seconds=30))
              # Later runs do not wait for a Pod whose node is down.
              machine.succeed(k + "get pod lost -n shop -o json | jq -e '.metadata.deletionTimestamp != null'")
          with subtest("a withdrawal goes on after a run that was interrupted once it had removed the Secret"):
              machine.succeed(writer + "delete secret web -n shop", external + "${lib.getExe unhurried.command}")
              machine.fail(k + "get deployment web -n shop")
          with subtest("an expired previous certificate does not block its successor"):
              expiry = int(machine.succeed("date +%s")) + 8
              stamp = machine.succeed(f"date -u -d @{expiry} +%Y%m%d%H%M%SZ").strip()
              machine.succeed(f"openssl x509 -req -in ${dir}/api.csr -CA ${dir}/ca.pem -CAkey ${dir}/ca.key -not_after {stamp} -out ${dir}/live.pem",
                              "cp ${dir}/api.key ${dir}/live.key", external + "${lib.getExe first.command}")
              machine.wait_until_succeeds(f"test $(date +%s) -gt {expiry}", timeout=timedelta(seconds=20))
              machine.succeed("cp ${dir}/next.pem ${dir}/live.pem", "cp ${dir}/next.key ${dir}/live.key")
              machine.fail(external + "${lib.getExe expiring.command} >/tmp/expiring 2>&1")
              machine.succeed("grep 'previous certificate has expired' /tmp/expiring", "grep 'Previous Kubernetes objects reapplied' /tmp/expiring", matches("next"))
              assert read("cm settings -n shop")["data"]["color"] == "red"
              # The record now holds the certificate that the rollback kept.
              machine.fail(external + "${lib.getExe expiring.command} >/tmp/expiring 2>&1")
              machine.succeed("grep 'Previous Kubernetes objects reapplied' /tmp/expiring", matches("next"))
              machine.fail("grep 'Cannot verify the previous credentials' /tmp/expiring")
          with subtest("only a Job that provably never started is replaced under its name"):
              tasks = "${(tasks false).bootstrap}"
              machine.succeed(k + f"create -f {tasks}/new/tasks", *(k + f"apply --server-side -f {tasks}/{part}" for part in ("admission", "access")))
              machine.succeed("${lib.getExe (tasks false).command}")
              # Resumed once. No controller runs Jobs here, so its status is that of a Job which never ran.
              for suspend in ("false", "true"):
                  machine.succeed(k + f"patch job resumed -n tasks --type=merge -p '{{\"spec\":{{\"suspend\":{suspend}}}}}'")
              owner = dict(apiVersion="batch/v1",kind="Job",name="started",uid=read("job started -n tasks")["metadata"]["uid"],controller=True)
              pod = dict(apiVersion="v1",kind="Pod",metadata=dict(name="started",namespace="tasks",ownerReferences=[owner]),spec=template["spec"])
              machine.succeed(k + "create sa default -n tasks", "echo " + shlex.quote(json.dumps(pod)) + " | " + k + "create -f -")
              # Stands in for the policy that bootstrap installs.
              isolation = [dict(apiVersion="admissionregistration.k8s.io/v1",kind=kind,metadata=dict(name="isolation"),spec=spec) for kind, spec in [
                  ("ValidatingAdmissionPolicy", dict(
                      matchConstraints=dict(resourceRules=[dict(apiGroups=["batch"],apiVersions=["v1"],operations=["CREATE"],resources=["jobs"])]),
                      validations=[dict(expression="!has(object.spec.template.spec.hostUsers) || !object.spec.template.spec.hostUsers",message="IDR Pod isolation requires hostUsers to be false or omitted")])),
                  ("ValidatingAdmissionPolicyBinding", dict(policyName="isolation",validationActions=["Deny"]))]]
              for policy in isolation:
                  machine.succeed("echo " + shlex.quote(json.dumps(policy)) + " | " + k + "create -f -")
              rejected = dict(apiVersion="batch/v1",kind="Job",metadata=dict(name="rejected",namespace="tasks"),spec=dict(template=dict(spec=dict(template["spec"],hostUsers=True))))
              machine.wait_until_fails("echo " + shlex.quote(json.dumps(rejected)) + " | " + k + "create --dry-run=server -f -")
              def jobs():
                  return {j["metadata"]["name"]: (j["metadata"]["uid"], j["spec"]["suspend"], j["spec"]["template"]["spec"].get("hostUsers")) for j in read("jobs -n tasks")["items"]}
              old = jobs()
              code, output = machine.execute("${lib.getExe (tasks true).command} 2>&1")
              assert code and "jobs/resumed" in output and "a task may already have started" in output, output
              new = jobs()
              assert new["fresh"][0] != old["fresh"][0] and new["fresh"][1:] == (True, None), new
              assert all(new[name] == old[name] and new[name][2] for name in ("resumed", "started")), new
              # A later attempt keeps the replacement and still refuses the others.
              machine.succeed(k + "delete job resumed -n tasks --cascade=foreground")
              code, output = machine.execute("${lib.getExe (tasks true).command} 2>&1")
              assert code and "jobs/started" in output and "a task may already have started" in output, output
              assert jobs()["fresh"] == new["fresh"] and jobs()["started"] == old["started"]
          with subtest("a retirement removes a StatefulSet with its Pods, also with ephemeral volumes"):
              sts = read("sts canary -n shop")["metadata"]["uid"]
              owner = dict(apiVersion="apps/v1",kind="StatefulSet",name="canary",uid=sts,controller=True)
              claim = dict(accessModes=["ReadWriteOnce"],resources=dict(requests=dict(storage="1Gi")))
              scratch = dict(name="scratch",ephemeral=dict(volumeClaimTemplate=dict(spec=claim)))
              # A standalone Pod of the same declaration, dropped without a retirement.
              create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="kept",annotations={"idr.io/state":"orders"}),spec=dict(template["spec"],volumes=[scratch])))
              kept = read("pod kept -n shop")["metadata"]["uid"]
              create(dict(apiVersion="v1",kind="Pod",metadata=dict(name="canary-0",ownerReferences=[owner]),spec=dict(template["spec"],volumes=[scratch])))
              # The claim that the ephemeral volume controller, which does not run here, would create
              holder = dict(apiVersion="v1",kind="Pod",name="canary-0",uid=read("pod canary-0 -n shop")["metadata"]["uid"],controller=True)
              create(dict(apiVersion="v1",kind="PersistentVolumeClaim",metadata=dict(name="canary-0-scratch",ownerReferences=[holder]),spec=claim))
              # Stands in for the grant that bootstrap installs for a retirement
              machine.succeed(k + "create role retire -n shop --verb=get,delete --resource=statefulsets --resource-name=canary",
                              k + "create rolebinding retire -n shop --role=retire --user=writer")
              # The declaration without the set, which retires it by the UID read from the cluster
              command = "${lib.getExe first.command}"
              plan = machine.succeed("grep -o '/nix/store/[^ ]*-kubernetes-state-plan.json' " + command).strip()
              entry = dict(apiVersion="apps/v1",kind="StatefulSet",name="canary",uid=sts)
              machine.succeed("jq --argjson entry " + shlex.quote(json.dumps(entry)) + " '(.scopes[] | select(.namespace == \"shop\")) |= (.resources |= map(select(.kind != \"StatefulSet\")) | .retire = [$entry])' " + plan + " >/tmp/retire.json",
                              f"sed 's|{plan}|/tmp/retire.json|' {command} >/tmp/retire", "chmod +x /tmp/retire", external + "/tmp/retire >/tmp/removals 2>&1",
                              f"grep 'Keeping undeclared .*/pods/kept.*{kept}' /tmp/removals")
              assert read("pod kept -n shop")["metadata"]["uid"] == kept
              machine.fail(k + "get sts canary -n shop")
              machine.wait_until_fails(k + "get pod canary-0 -n shop", timeout=timedelta(seconds=30))
              # Deleted with the Pod. Its protection keeps it, as no controller here releases it.
              machine.wait_until_succeeds(k + "get pvc canary-0-scratch -n shop -o json | jq -e '.metadata.deletionTimestamp != null'", timeout=timedelta(seconds=30))
          with subtest("a publisher recognizes the same rotation on a peer with a separate receipt"):
              drop = "${dropping.kept.bootstrap}"
              machine.succeed(k + f"create -f {drop}/new/drop", *(k + f"apply --server-side -f {drop}/{part}" for part in ("admission", "access")))
              publish = "${lib.getExe dropping.kept.command}"
              peer = "XDG_STATE_HOME=/var/lib/peer " + publish
              rotate = "openssl rand -hex -out ${dir}/drop-token 24"
              def revision():
                  return machine.succeed(k + "get secret token -n drop -o jsonpath='{.metadata.uid} {.metadata.resourceVersion}'").split()
              def generation():
                  return machine.succeed(k + "get deploy server -n drop -o jsonpath='{.metadata.generation}'")
              machine.succeed(rotate, publish, peer)
              uid, before = revision()
              original = generation()
              machine.succeed(rotate, peer)
              current = revision()
              released = generation()
              assert released != original
              assert current[0] == uid and current[1] != before
              machine.succeed("mv ${dir}/drop-token ${dir}/applied", rotate)
              machine.fail(publish + " >/tmp/different 2>&1")
              machine.succeed("grep 'Cannot verify the previous credentials' /tmp/different",
                              "mv ${dir}/applied ${dir}/drop-token", publish)
              assert revision() == current and generation() == released
          with subtest("a rollback goes on past what bootstrap no longer grants and leaves out a dropped namespace"):
              # As bootstrap does once the declaration has no ConfigMap left
              machine.succeed(k + "apply --server-side -f ${dropping.failing.bootstrap}/access")
              machine.fail("${lib.getExe dropping.failing.command} >/tmp/dropping 2>&1")
              machine.succeed("grep 'Not restoring ConfigMap note' /tmp/dropping", "grep 'Previous Kubernetes objects reapplied' /tmp/dropping")
              assert read("deployment server -n drop")["spec"]["replicas"] == 0
              # As bootstrap does once the namespace is gone from the declaration
              machine.succeed(*(k + f"delete -f {drop}/{part}/drop.json" for part in ("access", "admission")))
              machine.succeed("${lib.getExe dropping.gone.command}", k + "get secret token -n drop")
        '';
    };
  };
}
