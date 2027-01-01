# step-ca on alpha's mesh with an authority made at build time. The workload
# app on beta gets a server certificate by ACME, which step-ca validates over
# the mesh. The workload drain on beta gets and renews two certificates of its
# own, which no other workload gets. A Kubernetes control plane on beta runs on
# certificates from step-ca, serves a renewed one without a restart and
# restarts while step-ca is down. A person gets a client certificate with an
# ID token from a simulated identity provider, whose groups the provisioner's
# template turns into URI names; a token for another client is refused. Another
# gets an SSH certificate, and step-ca counts the refusal of one that its
# policy denies. A provisioner that a deployment adds applies by a reload, and a workload that
# was deployed before it then gets its certificate. A replaced intermediate
# applies by a reload too. A person outside the mesh reaches step-ca through an
# ingress, which passes its TLS through.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.step-ca = pkgs.testers.runNixOSTest ({
      meshFixture,
      postgresqlFixture,
      nodes,
      ...
    }: let
      caId = "5c5c5c5c5c5c";
      idpId = "1d1d1d1d1d1d";
      appId = "a9a9a9a9a9a9";
      gatewayId = "ccccccccccc1";
      drainId = "d0d0d0d0d0d0";
      apiId = "abababababab";
      earlyId = "eaeaeaeaeaea";
      k = top.idr-lib.kubernetes;
      parts = import ../client/parts.nix {inherit top lib;};
      promql = import ../../telemetry/checks/promql.nix {inherit lib;};
      collected = nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.ca;
      client = service: nodes.beta.system.services.${service}.idr.certificates.cluster.issue.client;
      earlyCertificate = commonName: let
        request =
          parts.request (client "early")
          // {
            client = {
              inherit commonName;
              organizations = [];
            };
          };
      in {
        ${parts.provisioner earlyId "cluster-client" request} = request // {service = earlyId;};
      };
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      psk = {exec = "printf %s ${meshFixture.psk}";};
      file = path: {
        exec = "cat ${path}";
        secrets = {};
      };
      issuer = "https://idp.example.test";
      # The authority, the provider's TLS and its signing key, and the keys of
      # ServiceAccount tokens and SSH certificates, which protect only test data.
      pki = pkgs.runCommand "step-ca-test-pki" {nativeBuildInputs = [pkgs.step-cli];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step certificate create "Test Root" root.crt root.key --profile root-ca --no-password --insecure --not-after 87600h
        # SCEP needs an RSA key.
        step certificate create "Test Intermediate" intermediate.crt intermediate.key --kty RSA --profile intermediate-ca --ca root.crt --ca-key root.key --no-password --insecure --not-after 87600h
        step certificate create "Next Intermediate" next.crt next.key --profile intermediate-ca --ca root.crt --ca-key root.key --no-password --insecure --not-after 87600h
        step certificate create idp.example.test idp.crt idp.key --profile leaf --ca root.crt --ca-key root.key --no-password --insecure --not-after 87600h
        step crypto jwk create signing.pub.json signing.json --kty RSA --size 2048 --use sig --alg RS256 --no-password --insecure
        step crypto keypair accounts.pub accounts.key --kty EC --crv P-256 --no-password --insecure
        step crypto keypair ssh.pub ssh.key --kty EC --crv P-256 --no-password --insecure
        chmod 0644 *.key signing.json
      '';
      groups = ''
        {{- $sans := .SANs }}
        {{- range .Token.groups }}{{ $sans = append $sans (dict "type" "uri" "value" (printf "urn:idr:group:%s" .)) }}{{ end }}
        {
          "subject": {{ toJson .Subject }},
          "sans": {{ toJson $sans }},
          "keyUsage": ["digitalSignature"],
          "extKeyUsage": ["clientAuth"]
        }
      '';
      peer = ports: {
        inherit psk;
        inbound = top.idr-lib.portRules (map (port: {
            proto = "tcp";
            inherit port;
          })
          ports);
      };
      # The CA with another path in its database secret.
      replaced.system.services.ca.idr.secrets.database.exec = lib.mkForce "printf %s /var/lib/step-ca-ca/replaced";
      # How a client in the API server's network calls it.
      connection = client: {
        server = "https://[::1]:6443";
        tlsServerName = "${apiId}.mesh";
        caFile = "${pki}/root.crt";
        inherit client;
      };
      collector = lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;};
      early = {
        imports = [top.self.modules.service.certificates waiting];
        idr.mesh.id = earlyId;
        idr.certificates.cluster = {
          id = caId;
          inherit psk;
          rootCertificate = "${pki}/root.crt";
          issue.client.client.commonName = "early";
        };
      };
      waiting = {
        process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "step-ca";

      defaults = {
        security.pki.certificateFiles = ["${pki}/root.crt"];
        environment.systemPackages = [pkgs.step-cli pkgs.openssl pkgs.jq];
      };

      nodes = {
        alpha = {
          imports = [
            collector
            top.self.modules.nixos.certificates
            top.self.modules.nixos.impermanence
            {
              options.idr.preset.impermanence = {
                enable = lib.mkOption {default = true;};
                persistDir = lib.mkOption {default = "/keep";};
              };
            }
          ];
          environment.persistence."/keep".directories = ["/var/lib/nixos"];
          # The preset creates the parent of DynamicUser state directories
          # before Impermanence creates the mount points inside it.
          system.activationScripts.createPersistentStorageDirs.text = lib.mkBefore ''
            ${pkgs.coreutils}/bin/install -d -o root -g root -m 0700 /keep/var/lib/private /var/lib/private
          '';
          # The person outside the mesh, at beta's ingress.
          networking.extraHosts = "192.168.1.2 ca.example.test";
          system.services = {
            orders = {
              imports = [postgresqlFixture.orders];
              idr.postgresql.clients.signer = {
                meshId = "5c5c5c5c5c5d";
                inherit psk;
              };
            };
            signer = {config, ...}: let
              pg = config.idr.postgresql-client.signer;
            in {
              imports = [top.self.modules.service.step-ca nodes.alpha.system.services.orders.idr.postgresql.clients.signer.module];
              idr.mesh.id = "5c5c5c5c5c5d";
              idr.step-ca = {
                rootCertificate = "${pki}/root.crt";
                certificate = "${pki}/intermediate.crt";
                key = file "${pki}/intermediate.key";
                settings = {
                  dnsNames = ["ca.example.test"];
                  db = {
                    type = "postgresql";
                    dataSource = "${pg.url}?sslmode=disable";
                    inherit (pg) database;
                  };
                  authority.provisioners = [
                    {
                      type = "ACME";
                      name = "acme";
                    }
                  ];
                };
              };
            };
            ca = {config, ...}: {
              idr.secrets.database.exec = "printf %s /var/lib/step-ca-ca/db";
              idr.secrets.issuing.exec = "cat ${pki}/intermediate.key";
              imports = [
                top.self.modules.service.step-ca
                nodes.beta.system.services.drain.idr.certificates.cluster.module
                nodes.beta.system.services.api.idr.certificates.cluster.module
                ./alert-tests.nix
              ];
              idr.mesh = {
                id = caId;
                peers.${caId}.psk = psk;
                peers.${idpId} = (peer []) // {names = ["idp.example.test"];};
                # ACME validates the names that app asks for at app itself.
                peers.${appId} = (peer [9000]) // {names = ["app.example.test"];};
                peers.${earlyId} = peer [9000];
              };
              idr.envoy.gateways.public = {
                id = gatewayId;
                inherit psk;
              };
              idr.step-ca = {
                # The old declaration must not satisfy the new request.
                certificates = earlyCertificate "former";
                allowed.${drainId} = {
                  commonNames = ["blue:drain"];
                  organizations = ["operators"];
                  domains = ["*.mesh" "10.96.0.1"];
                };
                gateways = ["public"];
                rootCertificate = "${pki}/root.crt";
                certificate = "${pki}/intermediate.crt";
                key = config.idr.secrets.issuing;
                settings = {
                  db = {
                    type = "badgerv2";
                    dataSource = config.idr.secrets.database;
                  };
                  dnsNames = ["ca.example.test"];
                  # step-ca listens there once it has something to serve.
                  insecureAddress = "127.0.0.1:9080";
                  ssh.userKey = "${pki}/ssh.key";
                  authority.policy.ssh.user.deny.principal = ["mallory"];
                  authority.provisioners = [
                    {
                      type = "ACME";
                      name = "acme";
                    }
                    {
                      type = "OIDC";
                      name = "people";
                      clientID = "step";
                      configurationEndpoint = "${issuer}/.well-known/openid-configuration";
                      options.x509.template = groups;
                      claims.enableSSHCA = true;
                    }
                  ];
                };
              };
            };
            idp = {
              imports = [top.self.modules.service.mesh];
              idr.mesh = {
                id = idpId;
                peers.${caId} = peer [443];
              };
              process.argv = ["${pkgs.python3}/bin/python3" "${./idp.py}" issuer "${pki}/signing.pub.json" "${pki}/idp.crt" "${pki}/idp.key"];
              systemd.service.serviceConfig.AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
            };
          };
          specialisation.database.configuration = replaced;
          specialisation.crl.configuration = {
            imports = [replaced];
            system.services.ca.idr.step-ca.settings.crl.enabled = true;
          };
          specialisation.scep.configuration = {
            imports = [replaced];
            system.services.ca.idr.step-ca.settings.authority.provisioners = [
              {
                type = "SCEP";
                name = "devices";
                challenge = "test";
              }
            ];
          };
          # A deployment adds provisioners.
          specialisation.added.configuration = {config, ...}: {
            # The fixture derives access from the booted machines. Only this
            # generation also registers early on alpha.
            idr.etcd.clusters.main.rbac = let
              access = meshFixture.rbac (nodes // {alpha = config;});
            in {
              roles = lib.mkForce access.roles;
              users = lib.mkForce access.users;
            };
            system.services.early = early;
            system.services.ca.idr.step-ca = {
              settings.authority.provisioners = [
                {
                  type = "ACME";
                  name = "servers";
                }
              ];
              certificates = earlyCertificate "early";
            };
          };
          specialisation.intermediate.configuration.system.services.ca.idr = {
            secrets.issuing.exec = lib.mkForce "cat ${pki}/next.key";
            step-ca.certificate = lib.mkForce "${pki}/next.crt";
          };
        };
        beta = {
          imports = [top.self.modules.nixos.certificates collector];
          # Over the fixture's own mkForce, for the control plane.
          virtualisation.memorySize = lib.mkOverride 40 3072;
          environment.systemPackages = [pkgs.kubectl];
          environment.etc."kubernetes/admin".source = k.kubeconfigFile pkgs (connection nodes.beta.system.services.api.idr.certificates.cluster.issue.bootstrap);
          system.services.store = {
            idr.network.join = "api";
            process.argv = ["${pkgs.etcd}/bin/etcd" "--data-dir=/var/lib/test"];
            systemd.service.serviceConfig = {
              Type = "notify";
              User = "root";
            };
          };
          system.services.api = {config, ...}: let
            inherit (config.idr.certificates.cluster) issue;
          in {
            imports = with top.self.modules.service; [kube-apiserver certificates];
            idr.mesh.id = apiId;
            idr.certificates.cluster = {
              id = caId;
              inherit psk;
              rootCertificate = "${pki}/root.crt";
              issue =
                k.controlPlaneCertificates {
                  meshId = apiId;
                  serviceAddresses = ["10.96.0.1"];
                  kubeletUser = "blue:kubelet-caller";
                }
                // {
                  bootstrap.client = {
                    commonName = "blue:bootstrap";
                    organizations = ["system:masters"];
                  };
                };
            };
            idr.kube-apiserver = {
              bindAddress = "::";
              advertiseAddress = "10.200.0.1";
              serviceClusterIPRange = "10.96.0.0/16";
              serving = issue.api;
              clientCAFile = "${pki}/root.crt";
              etcd.servers = ["http://127.0.0.1:2379"];
              serviceAccount = {
                issuers = ["https://kubernetes.default.svc"];
                audiences = ["https://kubernetes.default.svc"];
                signingKey = file "${pki}/accounts.key";
                keyFiles = ["${pki}/accounts.pub"];
              };
              kubelet = {
                caFile = "${pki}/root.crt";
                client = issue.kubelet;
              };
            };
          };
          system.services.manager = {
            imports = [top.self.modules.service.kube-controller-manager];
            idr.network.join = "api";
            idr.kube-controller-manager.api = connection nodes.beta.system.services.api.idr.certificates.cluster.issue.manager;
          };
          system.services.scheduler = {
            imports = [top.self.modules.service.kube-scheduler];
            idr.network.join = "api";
            idr.kube-scheduler.api = connection nodes.beta.system.services.api.idr.certificates.cluster.issue.scheduler;
          };
          # A service that reads its certificate when it starts.
          system.services.drain = {config, ...}: let
            inherit (config.idr.certificates.cluster) issue;
          in {
            imports = [top.self.modules.service.certificates];
            idr.mesh.id = drainId;
            idr.certificates.cluster = {
              id = caId;
              inherit psk;
              rootCertificate = "${pki}/root.crt";
              issue = {
                client.client = {
                  commonName = "blue:drain";
                  organizations = ["operators"];
                };
                https = {
                  domains = ["${drainId}.mesh" "10.96.0.1"];
                  validDays = 2;
                };
              };
            };
            idr.secrets-used = [issue.client.cert issue.client.certKey];
            idr.secrets-restarts = [issue.client.cert.restartTarget];
            idr.telemetry.alerts.idr-certificates.tests = let
              held = source: certificate: values: {
                series = ''idr_certificate_held{source="${source}", machine="beta", certificate="${certificate}"}'';
                inherit values;
              };
              at = eval_time: exp_alerts: {
                inherit eval_time exp_alerts;
                alertname = "IdrCertificateMissing";
              };
            in [
              {
                interval = "1m";
                input_series = [
                  (held "drain" "cluster-https" "0x15 1")
                  (held "drain" "cluster-client" "1x16")
                  (held "api" "cluster-https" "0x16")
                ];
                alert_rule_test = [
                  (at "14m" [])
                  (at "15m" [
                    {
                      exp_labels = {
                        source = "drain";
                        machine = "beta";
                        certificate = "cluster-https";
                      };
                      exp_annotations.summary = "drain on beta lacks the requested certificate cluster-https. See the journal of drain-certificates.service.";
                    }
                  ])
                  (at "16m" [])
                ];
              }
            ];
            process.argv = [
              (lib.getExe (pkgs.writeShellScriptBin "drain" ''
                cat ${issue.client.cert.path} ${issue.client.certKey.path} > /run/drain/started
                exec sleep infinity
              ''))
            ];
            systemd.service.serviceConfig = {
              DynamicUser = true;
              SupplementaryGroups = [issue.client.cert.group];
              RuntimeDirectory = "drain";
              Restart = "always";
            };
          };
          # One whose machine is deployed before step-ca's.
          system.services.early = early;
          # The reader needs the certificate even to start. Its writer's
          # workload runs without it.
          specialisation.reader.configuration.system.services.reader = let
            inherit (nodes.beta.system.services.early.idr.certificates.cluster.issue) client;
          in {
            imports = [waiting];
            idr.network.join = "early";
            idr.secrets-used = [client.cert];
            systemd.service.serviceConfig = {
              LoadCredential = "client:${client.cert.path}";
              ExecStartPre = ["${pkgs.openssl}/bin/openssl x509 -in %d/client -noout -subject -nameopt RFC2253"];
            };
          };
          # Another one in drain's network, which uses the same certificate.
          system.services.sidecar = let
            inherit (nodes.beta.system.services.drain.idr.certificates.cluster.issue) client;
          in {
            idr.network.join = "drain";
            idr.secrets-used = [client.cert];
            process.argv = [(lib.getExe (pkgs.writeShellScriptBin "sidecar" "test -r ${client.cert.path} && exec sleep infinity"))];
            systemd.service.serviceConfig = {
              DynamicUser = true;
              SupplementaryGroups = [client.cert.group];
            };
          };
          # As the base preset sets it.
          networking.firewall.filterForward = true;
          system.services.gateway = {
            imports = [top.self.modules.service.envoy nodes.alpha.system.services.ca.idr.envoy.gateways.public.module];
            idr.network.links.physical.publish.https = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 443;
            };
            idr.mesh = {
              id = gatewayId;
            };
            idr.envoy.resources.listeners = [
              {
                name = "https";
                address.socket_address = {
                  address = "::";
                  port_value = 443;
                  ipv4_compat = true;
                };
                listener_filters = [
                  {
                    name = "envoy.filters.listener.tls_inspector";
                    typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                  }
                ];
                filter_chain_matcher.matcher_tree = {
                  input = {
                    name = "server-name";
                    typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
                  };
                  custom_match = {
                    name = "domains";
                    typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                  };
                };
              }
            ];
          };
        };
        beta.system.services.client = {
          imports = [top.self.modules.service.mesh waiting];
          idr.mesh = {
            id = appId;
            peers.${caId} = (peer [80]) // {names = ["ca.example.test"];};
          };
        };
      };

      testScript = assert promql.tested "ca" nodes.alpha.system.services.ca {inherit (collected.alerts) idr-step-ca-operations;}; ''
        ${meshFixture.script}

        # A command of step ca in the client, at step-ca through the mesh.
        def ca(command):
            return inside(f"step ca {command} --ca-url https://ca.example.test:9000 --root ${pki}/root.crt", "client")

        def token(claims):
            now = int(alpha.succeed("date +%s"))
            payload = json.dumps({"email": "alice@example.test", "groups": ["analysts", "operators"]} | claims)
            return alpha.succeed(f"echo '{payload}' | step crypto jwt sign --key ${pki}/signing.json --iss ${issuer} --aud {claims.get('aud', 'step')} --sub alice --nbf {now - 60} --iat {now} --exp {now + 300}").strip()

        def inspect(path):
            return json.loads(beta.succeed(inside(f"step certificate inspect {path} --format json", "client")))

        start_all()
        for service in ("ca", "idp"):
            wait_registered(alpha, service)
        wait_registered(beta, "client")
        beta.wait_until_succeeds(ca("health"), timeout=90)

        with subtest("the CA waits for its new PostgreSQL database on first boot"):
            alpha.wait_for_unit("signer.service")
            assert alpha.succeed("systemctl show signer.service -p NRestarts --value").strip() == "0"

        with subtest("the collector reaches step-ca's metrics"):
            alpha.wait_for_unit("telemetry-collector.service")
            scrape = inside("${lib.getExe pkgs.curl} -fsS http://${collected.metrics.step-ca.address}/metrics", "telemetry-collector")
            metrics = alpha.wait_until_succeeds(scrape + " | grep -E '^step_ca_(uptime_seconds|kms_errors) '", timeout=60)
            assert "step_ca_uptime_seconds " in metrics and "step_ca_kms_errors " in metrics, metrics

        with subtest("the machine measures when step-ca's own certificate expires"):
            alpha.succeed("grep 'idr_secret_certificate_expiry_seconds{secret=\"ca-issuing\"}' /run/idr-secrets-certificates/metrics.prom")

        with subtest("app gets a server certificate by ACME, which step-ca validates over the mesh"):
            beta.succeed(ca("certificate app.example.test /tmp/app.crt /tmp/app.key --provisioner acme --standalone --force"))
            certificate = inspect("/tmp/app.crt")
            assert certificate["extensions"]["subject_alt_name"]["dns_names"] == ["app.example.test"], certificate
            assert certificate["issuer_dn"] == "CN=Test Intermediate", certificate
            alpha.succeed(scrape + " | grep -F 'step_ca_x509_signed_total{provisioner=\"acme\",success=\"true\"} '")

        with subtest("a workload gets the certificates that it declares"):
            beta.wait_for_unit("drain.service", timeout=180)
            # It waited for the first certificate too.
            beta.wait_for_unit("sidecar.service", timeout=30)
            kept = "/var/lib/idr-certificates/drain/cluster-"
            x509 = "openssl x509 -noout -nameopt RFC2253 -in "
            assert beta.succeed(x509 + kept + "client/current/cert.pem -subject").strip() == "subject=CN=blue:drain,O=operators"
            text = beta.succeed(x509 + kept + "https/current/cert.pem -ext subjectAltName,extendedKeyUsage")
            assert "DNS:${drainId}.mesh, IP Address:10.96.0.1" in text and "Server" in text and "Client" not in text, text
            for name in ["client", "https"]:
                beta.succeed(f"openssl verify -CAfile ${pki}/root.crt -untrusted {kept}{name}/current/cert.pem {kept}{name}/current/cert.pem")
            # It started with them, as a reader of its own files.
            beta.succeed(f"cat {kept}client/current/pair.pem | cmp - /run/drain/started")
            assert beta.succeed(f"stat -Lc '%U %a' {kept}client/current/key.pem").strip() == "root 640"

        with subtest("no other workload gets them"):
            address = beta.succeed(inside("ip -j -6 address show dev idr-mesh scope global | jq -r .[0].addr_info[0].local", "client")).strip()
            beta.fail(ca(f"certificate {address} /tmp/stolen.crt /tmp/stolen.key --provisioner ${parts.provisioner drainId "cluster-client" (client "drain")} --standalone --force"))
            alpha.succeed("journalctl -u ca -o cat | grep -F 'is not an instance of ${drainId}'")
            # Nor can whoever has its key renew one.
            beta.fail(inside(f"step ca renew --force --out /tmp/renewed.crt {kept}client/current/cert.pem {kept}client/current/key.pem --ca-url https://${caId}.mesh:9000 --root ${pki}/root.crt", "drain"))
            alpha.succeed("journalctl -u ca -o cat | grep -F 'renew is disabled for provisioner'")
            alpha.succeed(scrape + " | grep -E '^step_ca_x509_renewed_total[{].*success=\"false\".*[}] [1-9]'")

        in_api = "nsenter --net=/run/idr-mesh-netns/api/namespace "
        kubectl = in_api + "kubectl --kubeconfig=/etc/kubernetes/admin "

        # The controller manager gives each namespace the root.
        def published(namespace):
            return kubectl + f"get configmap kube-root-ca.crt -n {namespace} -o json | jq -j '.data[\"ca.crt\"]' | cmp - ${pki}/root.crt"

        with subtest("a Kubernetes control plane runs on certificates from step-ca"):
            beta.wait_until_succeeds(kubectl + "get --raw=/readyz", timeout=120)
            beta.wait_until_succeeds(published("default"), timeout=120)
            beta.wait_until_succeeds(kubectl + "get lease -n kube-system kube-scheduler", timeout=60)

        def renew(name, owner="drain"):
            # Due, as after a third of its life.
            current = f"/var/lib/idr-certificates/{owner}/cluster-{name}/current"
            beta.succeed(f"jq '.renew_at = 0' {current}/record.json > /tmp/record && cat /tmp/record > {current}/record.json")
            before = beta.succeed(f"cat {current}/cert.pem")
            timer = f"{owner}-certificates.timer"
            beta.succeed(f"mkdir -p /run/systemd/system/{timer}.d", f"printf '[Timer]\\nOnActiveSec=1s\\nRandomizedDelaySec=0\\nAccuracySec=1s\\n' > /run/systemd/system/{timer}.d/now.conf", "systemctl daemon-reload", f"systemctl restart {timer}")
            return before

        def restore_timer(owner):
            timer = f"{owner}-certificates.timer"
            beta.succeed(f"rm -r /run/systemd/system/{timer}.d", "systemctl daemon-reload", f"systemctl restart {timer}")

        with subtest("a renewed certificate reaches the service that reads it at its start"):
            before = renew("client")
            beta.wait_until_fails(f"printf %s '{before}' | cmp - {kept}client/current/cert.pem", timeout=60)
            beta.wait_until_succeeds(f"cat {kept}client/current/pair.pem | cmp - /run/drain/started", timeout=60)
            assert beta.succeed(f"ls -d {kept}client/2*").count("\n") == 1
            # Nothing to do, so nothing is asked.
            renewed = beta.succeed(f"cat {kept}client/current/record.json")
            beta.succeed("systemctl start drain-certificates")
            assert beta.succeed(f"cat {kept}client/current/record.json") == renewed

        with subtest("the API server serves a renewed certificate without a restart"):
            invocations = "systemctl show -p InvocationID --value api manager scheduler"
            running = beta.succeed(invocations)
            served = in_api + "openssl s_client -connect '[::1]:6443' -servername ${apiId}.mesh </dev/null 2>/dev/null | openssl x509 -noout -serial"
            first = beta.succeed(served).strip()
            renew("api", "api")
            stored = "openssl x509 -noout -serial -in /var/lib/idr-certificates/api/cluster-api/current/cert.pem"
            # It also reads its files once a minute.
            beta.wait_until_succeeds(f'test "$({stored})" != {first} && test "$({served})" = "$({stored})"', timeout=90)
            beta.succeed(kubectl + "get --raw=/readyz")
            assert beta.succeed(invocations) == running
            restore_timer("api")

        with subtest("an outage of the authority only matters once a certificate is missing"):
            alpha.succeed("systemctl stop ca")
            before = renew("client")
            # A control plane restarts with the certificates that it has.
            beta.succeed("timeout 60 systemctl restart api manager scheduler")
            beta.wait_until_succeeds(kubectl + "get --raw=/readyz", timeout=60)
            beta.succeed(kubectl + "create namespace outage")
            beta.wait_until_succeeds("journalctl -u drain-certificates -o cat | grep -F 'certificate cluster-client: step-ca gave none'", timeout=90)
            assert beta.succeed(f"cat {kept}client/current/cert.pem") == before
            # Even though the next is due, a start does not wait for it.
            restore_timer("drain")
            beta.wait_until_succeeds("systemctl show -p ActiveState --value drain-certificates | grep -x inactive", timeout=60)
            beta.succeed("timeout 10 systemctl restart drain")
            beta.wait_until_succeeds(f"cat {kept}client/current/pair.pem | cmp - /run/drain/started", timeout=10)
            beta.succeed(f"rm -r {kept}https/current", "systemctl --no-block restart drain-certificates")
            held = "grep -Fx 'idr_certificate_held{certificate=\"cluster-https\"} %d' /run/drain-certificates/held.prom"
            beta.wait_until_succeeds(held % 0, timeout=15)
            beta.succeed("systemctl show -p ActiveState --value drain-certificates | grep -x activating")
            # A renewal that is due but failed leaves the certificate in hand.
            beta.succeed(held.replace("cluster-https", "cluster-client") % 1)
            alpha.succeed("systemctl start ca")
            beta.wait_until_succeeds(f"test -e {kept}https/current/cert.pem", timeout=120)
            beta.wait_until_succeeds(held % 1, timeout=20)
            # The controller manager that started during the outage leads once
            # the last one's lease has ended.
            beta.wait_until_succeeds(published("outage"), timeout=90)

        with subtest("a person's certificate names their groups"):
            # step-ca reloads once it reaches the provider, if not at its
            # start, and refuses tokens from before its reload.
            def initialized(_):
                status, out = beta.execute(inside("${pkgs.curl}/bin/curl --silent --fail --cacert ${pki}/root.crt https://ca.example.test:9000/provisioners", "client"))
                return status == 0 and any(p.get("name") == "people" and "state" not in p for p in json.loads(out)["provisioners"])
            retry(initialized, 90)
            beta.succeed(ca(f"certificate alice@example.test /tmp/alice.crt /tmp/alice.key --token {token({})} --force"))
            uris = inspect("/tmp/alice.crt")["extensions"]["subject_alt_name"]["uniform_resource_identifiers"]
            assert "urn:idr:group:analysts" in uris and "urn:idr:group:operators" in uris, uris

        with subtest("a token for another client is refused"):
            beta.fail(ca(f"certificate alice@example.test /tmp/other.crt /tmp/other.key --token {token({'aud': 'other'})} --force"))

        with subtest("step-ca counts signed and refused SSH certificates"):
            def ssh(name):
                email = f"{name}@example.test"
                return inside(f"step ssh certificate {email} /tmp/ssh-{name} --token {token({'email': email})} --no-password --insecure --force --ca-url https://ca.example.test:9000 --root ${pki}/root.crt", "client")

            # Only the policy tells the two requests apart.
            beta.succeed(ssh("bob"))
            beta.fail(ssh("mallory"))
            for labels in ('success="true",type="user"', 'success="false",type="unknown"'):
                alpha.succeed(scrape + f" | grep -E '^step_ca_ssh_signed_total[{{]provisioner=\"people\",{labels}[}}] [1-9]'")

        with subtest("a provisioner that a deployment adds applies by a reload"):
            # Deploy the reader before step-ca knows the certificate.
            beta.wait_for_unit("early.service", timeout=120)
            beta.wait_until_succeeds("systemctl is-active early-certificates", timeout=120)
            beta.succeed("/run/booted-system/specialisation/reader/bin/switch-to-configuration test")
            beta.wait_for_unit("reader-first-certificate.service", timeout=30)
            beta.succeed("systemctl show -p ActiveState --value reader | grep -x inactive", "systemctl is-active early")
            metric = "grep -Fx 'idr_certificate_held{certificate=\"cluster-client\"} %d' /run/idr-telemetry/files/early/certificates.prom"
            beta.wait_until_succeeds(metric % 0, timeout=30)
            running = alpha.succeed("systemctl show ca.service --property=MainPID --value")
            # The first client on a running host gets a new persistent mount.
            local = "/keep/var/lib/idr-certificates/early/cluster-client/current/cert.pem"
            alpha.fail("test -e " + local)
            alpha.succeed("/run/booted-system/specialisation/added/bin/switch-to-configuration test")
            alpha.wait_until_succeeds("openssl x509 -in " + local + " -noout -subject -nameopt RFC2253 | grep -Fx 'subject=CN=early'", timeout=90)
            beta.wait_until_succeeds(ca("provisioner list") + " | grep -q '\"servers\"'", timeout=60)
            assert alpha.succeed("systemctl show ca.service --property=MainPID --value") == running
            beta.wait_until_succeeds("test -e /var/lib/idr-certificates/early/cluster-client/current/cert.pem", timeout=90)
            beta.wait_until_succeeds("systemctl is-active reader", timeout=30)
            beta.succeed("journalctl -u reader -o cat | grep -Fx 'subject=CN=early'")
            beta.wait_until_succeeds(metric % 1, timeout=30)

        with subtest("step-ca signs with a replaced intermediate after a reload"):
            alpha.succeed("/run/booted-system/specialisation/intermediate/bin/switch-to-configuration test")
            beta.wait_until_succeeds(ca("certificate app.example.test /tmp/next.crt /tmp/next.key --provisioner acme --standalone --force") + " && " + inside("openssl x509 -noout -issuer -in /tmp/next.crt", "client") + " | grep -F 'Next Intermediate'", timeout=60)
            assert alpha.succeed("systemctl show ca.service --property=MainPID --value") == running

        with subtest("a new database secret at the same path restarts the CA"):
            alpha.succeed("/run/booted-system/specialisation/database/bin/switch-to-configuration test")
            alpha.wait_until_succeeds("test -d /var/lib/step-ca-ca/replaced", timeout=60)
            assert alpha.succeed("systemctl show ca.service --property=MainPID --value") != running

        with subtest("the plain HTTP listener starts and ends with what it serves"):
            def get(url):
                return inside(f"${lib.getExe pkgs.curl} -fsS --insecure -o /dev/null '{url}'", "ca")

            def switch(name):
                alpha.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test")
                # In its own namespace, before the mesh finds it ready.
                alpha.wait_until_succeeds(get("https://[::1]:9000/health"), timeout=30)
                assert alpha.succeed("systemctl show ca.service --property=NRestarts --value").strip() == "0"

            switch("crl")
            alpha.wait_until_succeeds(get("http://127.0.0.1:9080/crl"), timeout=10)
            switch("database")
            # Any answer, also a refusal, would be an open listener.
            alpha.fail(get("http://127.0.0.1:9080/crl").replace("-fsS", "-sS"))
            switch("scep")
            alpha.wait_until_succeeds(get("http://127.0.0.1:9080/scep/devices?operation=GetCACaps"), timeout=10)

        with subtest("a person outside the mesh reaches step-ca through the ingress"):
            wait_registered(beta, "gateway")
            alpha.wait_until_succeeds("step ca health --ca-url https://ca.example.test --root ${pki}/root.crt", timeout=60)
      '';
    });
  };
}
