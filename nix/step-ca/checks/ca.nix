# step-ca on alpha's mesh with an authority made at build time. The workload
# app on beta gets a server certificate by ACME, which step-ca validates over
# the mesh, and a person's client certificate with an ID token from a
# simulated identity provider, whose groups the provisioner's template turns
# into URI names; a token for another client is refused. A provisioner that
# a deployment adds applies by a reload. A person outside the mesh reaches
# step-ca through an ingress, which passes its TLS through.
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
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      psk = {exec = "printf %s ${meshFixture.psk}";};
      file = path: {
        exec = "cat ${path}";
        secrets = {};
      };
      issuer = "https://idp.example.test";
      # The authority, the provider's TLS and its signing key, which protect
      # only test data.
      pki = pkgs.runCommand "step-ca-test-pki" {nativeBuildInputs = [pkgs.step-cli];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step certificate create "Test Root" root.crt root.key --profile root-ca --no-password --insecure --not-after 87600h
        # SCEP needs an RSA key.
        step certificate create "Test Intermediate" intermediate.crt intermediate.key --kty RSA --profile intermediate-ca --ca root.crt --ca-key root.key --no-password --insecure --not-after 87600h
        step certificate create idp.example.test idp.crt idp.key --profile leaf --ca root.crt --ca-key root.key --no-password --insecure --not-after 87600h
        step crypto jwk create signing.pub.json signing.json --kty RSA --size 2048 --use sig --alg RS256 --no-password --insecure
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
      waiting = {
        process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "step-ca";

      defaults = {
        security.pki.certificateFiles = ["${pki}/root.crt"];
        environment.systemPackages = [pkgs.step-cli];
      };

      nodes = {
        alpha = {
          imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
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
              imports = [top.self.modules.service.step-ca];
              idr.mesh = {
                id = caId;
                peers.${caId}.psk = psk;
                peers.${idpId} = (peer []) // {names = ["idp.example.test"];};
                # ACME validates the names that app asks for at app itself.
                peers.${appId} = (peer [9000]) // {names = ["app.example.test"];};
              };
              idr.envoy.gateways.public = {
                id = gatewayId;
                inherit psk;
              };
              idr.step-ca = {
                gateways = ["public"];
                rootCertificate = "${pki}/root.crt";
                certificate = "${pki}/intermediate.crt";
                key = file "${pki}/intermediate.key";
                settings = {
                  db = {
                    type = "badgerv2";
                    dataSource = config.idr.secrets.database;
                  };
                  dnsNames = ["ca.example.test"];
                  # step-ca listens there once it has something to serve.
                  insecureAddress = "127.0.0.1:9080";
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
          # A deployment adds a provisioner.
          specialisation.added.configuration.system.services.ca.idr.step-ca.settings.authority.provisioners = [
            {
              type = "ACME";
              name = "servers";
            }
          ];
        };
        beta = {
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

      testScript = ''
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
            address = "${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.ca.metrics.step-ca.address}"
            alpha.wait_until_succeeds(inside(f"${lib.getExe pkgs.curl} -fsS http://{address}/metrics | grep '^step_ca_uptime_seconds '", "telemetry-collector"), timeout=60)

        with subtest("app gets a server certificate by ACME, which step-ca validates over the mesh"):
            beta.succeed(ca("certificate app.example.test /tmp/app.crt /tmp/app.key --provisioner acme --standalone --force"))
            certificate = inspect("/tmp/app.crt")
            assert certificate["extensions"]["subject_alt_name"]["dns_names"] == ["app.example.test"], certificate
            assert certificate["issuer_dn"] == "CN=Test Intermediate", certificate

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

        with subtest("a provisioner that a deployment adds applies by a reload"):
            running = alpha.succeed("systemctl show ca.service --property=MainPID --value")
            alpha.succeed("/run/booted-system/specialisation/added/bin/switch-to-configuration test")
            beta.wait_until_succeeds(ca("provisioner list") + " | grep -q '\"servers\"'", timeout=60)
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
