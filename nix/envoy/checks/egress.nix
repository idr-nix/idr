top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    domain = "api.example.test";
    # Another name of the API, which an application also calls over HTTPS.
    alias = "alias.example.test";
    typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    egressId = "666666666666";
    partnerId = "aaaaaaaaaaaa";
    partnerDomain = "partner.example.test";
    # The egress CA's secret, and the one that replaces it.
    caSecret = "public-test-egress-ca";
    rotatedSecret = "public-test-egress-ca-rotated";
    # Another shared CA of a later generation, as an instance with the rotated
    # secret could propose.
    replacementCa = guestPkgs.runCommand "envoy-egress-replacement-ca" {nativeBuildInputs = [guestPkgs.openssl guestPkgs.jq];} ''
      mkdir $out
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
      openssl req -x509 -new -key ca.key -subj /CN=replacement-ca -days 3650 -out $out/ca.pem
      openssl pkcs8 -topk8 -v2 aes-256-cbc -in ca.key -passout pass:${rotatedSecret} -out encrypted.pem
      jq -n --rawfile certificate $out/ca.pem --rawfile key encrypted.pem \
        '{generation: 100, certificates: [$certificate], keys: [$key]}' > $out/value.json
    '';
    # Passphrases that the egress gets later, and one that it never gets.
    thirdSecret = "public-test-egress-ca-third";
    unrelatedSecret = "public-test-egress-ca-unrelated";
    lostSecret = "public-test-egress-ca-lost";
    # A CA that the replacement signs, as an instance whose passphrase is lost
    # with it proposed: the egress cannot open it.
    lostCa = guestPkgs.runCommand "envoy-egress-lost-ca" {nativeBuildInputs = [guestPkgs.openssl guestPkgs.jq];} ''
      mkdir $out
      jq -r '.keys[0]' ${replacementCa}/value.json | openssl pkey -passin pass:${rotatedSecret} -out signer.key
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
      openssl req -x509 -new -key ca.key -subj /CN=lost-ca -days 3650 -out $out/ca.pem
      printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > extensions
      openssl x509 -in $out/ca.pem -CA ${replacementCa}/ca.pem -CAkey signer.key -set_serial 7 -days 3650 \
        -extfile extensions -out cross.pem
      openssl pkcs8 -topk8 -v2 aes-256-cbc -in ca.key -passout pass:${lostSecret} -out encrypted.pem
      jq -n --rawfile certificate $out/ca.pem --rawfile signer ${replacementCa}/ca.pem --rawfile key encrypted.pem \
        --rawfile cross cross.pem \
        '{generation: 101, certificates: [$certificate, $signer], keys: [$key], cross: [{certificate: $cross, signer: 1}]}' \
        > $out/value.json
    '';
    # A CA unrelated to the egress's, under a passphrase it has only later.
    unrelatedCa = guestPkgs.runCommand "envoy-egress-unrelated-ca" {nativeBuildInputs = [guestPkgs.openssl guestPkgs.jq];} ''
      mkdir $out
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
      openssl req -x509 -new -key ca.key -subj /CN=unrelated-ca -days 3650 -out $out/ca.pem
      openssl pkcs8 -topk8 -v2 aes-256-cbc -in ca.key -passout pass:${unrelatedSecret} -out encrypted.pem
      jq -n --rawfile certificate $out/ca.pem --rawfile key encrypted.pem \
        '{generation: 200, certificates: [$certificate], keys: [$key]}' > $out/value.json
    '';
    # A CA and the stand-in API's certificate, made for this test only.
    pki = guestPkgs.runCommand "envoy-egress-pki" {nativeBuildInputs = [guestPkgs.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=envoy-egress-test-ca -keyout ca.key -out $out/ca.pem
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=${domain} -keyout $out/api.key -out api.csr
      printf 'subjectAltName=DNS:${domain}\n' > extensions
      openssl x509 -req -in api.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 3650 \
        -extfile extensions -out $out/api.pem
    '';
    # The API over TLS, checked against the test CA.
    api = {
      name = "api";
      type = "STATIC";
      load_assignment = {
        cluster_name = "api";
        endpoints = [
          {
            lb_endpoints = [
              {
                endpoint.address.socket_address = {
                  address = hosts.alpha.address;
                  port_value = 443;
                };
              }
            ];
          }
        ];
      };
      transport_socket = {
        name = "envoy.transport_sockets.tls";
        typed_config =
          typed "transport_sockets.tls.v3.UpstreamTlsContext"
          // {
            sni = domain;
            common_tls_context.validation_context = {
              trusted_ca.filename = "${pki}/ca.pem";
              match_typed_subject_alt_names = [
                {
                  san_type = "DNS";
                  matcher.exact = domain;
                }
              ];
            };
          };
      };
    };
    idle = {
      process.argv = [(lib.getExe' guestPkgs.coreutils "sleep") "infinity"];
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
  in {
    checks.envoy-egress = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      router = {
        name = "envoy.filters.http.router";
        typed_config = typed "filters.http.router.v3.Router";
      };
      httpListener = {
        name = "http";
        address.socket_address = {
          address = "::";
          port_value = 80;
        };
      };
      internet = {
        dns.upstream = "physical";
        links.physical.routes = top.idr-lib.uplinkRoutes [
          {
            proto = "tcp";
            port = 443;
            destinations = [hosts.alpha.address];
          }
        ];
      };
      peer = id: {
        inherit id;
        psk.exec = "printf %s ${meshFixture.psk}";
      };
      # An application that may call one path of the API through the egress,
      # which can add the application's key to its requests, and, with tls,
      # also over HTTPS.
      client = {
        path,
        gateway ? "api",
        hostname ? domain,
        key ? null,
        tls ? false,
      }: {config, ...}: let
        id = config.idr.mesh.id;
        manager = {
          name = "envoy.filters.network.http_connection_manager";
          typed_config =
            typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
            // {
              stat_prefix = id;
              rds.route_config_name = id;
              http_filters =
                lib.optional (key != null) {
                  name = "envoy.filters.http.credential_injector";
                  typed_config =
                    typed "filters.http.credential_injector.v3.CredentialInjector"
                    // {
                      overwrite = true;
                      credential = {
                        name = "envoy.http.injected_credentials.generic";
                        typed_config = typed "http.injected_credentials.generic.v3.Generic" // {credential.name = "${id}-key";};
                      };
                    };
                }
                ++ [router];
            };
        };
      in {
        idr.envoy.gateways.${gateway}.egress = {
          domains = [hostname] ++ lib.optional tls alias;
          tls = lib.optionals tls [hostname alias];
          secrets = lib.optionalAttrs (key != null) {"${id}-key".exec = "printf %s '${key}'";};
          envoy.resources = {
            listeners =
              [
                {
                  name = "http";
                  filter_chains =
                    [
                      {
                        name = "${id}-http";
                        filters = [manager];
                      }
                    ]
                    # By application protocol, which plain HTTP does not
                    # offer: Envoy loads their matcher, and the connections
                    # go on to the chain above.
                    ++ map (protocol: {
                      name = "${id}-${protocol}";
                      filter_chain_match.application_protocols = [protocol];
                      filters = [manager];
                    }) ["h2" "http/1.1"];
                }
              ]
              ++ lib.optional tls {
                name = "https";
                filter_chains = map (host: {
                  # This application's, as it defines it, whatever its
                  # name. The alias's chain names no server name: it takes
                  # this application's other names.
                  name = host;
                  filter_chain_match = lib.optionalAttrs (host == hostname) {server_names = [host];};
                  transport_socket = {
                    name = "envoy.transport_sockets.tls";
                    typed_config =
                      typed "transport_sockets.tls.v3.DownstreamTlsContext"
                      // {common_tls_context.tls_certificate_sds_secret_configs = [{name = "tls:${host}";}];};
                  };
                  filters = [manager];
                }) [hostname alias];
              };
            routes = [
              {
                name = id;
                virtual_hosts = [
                  {
                    name = "api";
                    domains = [hostname] ++ lib.optional tls alias;
                    routes = [
                      {
                        match.prefix = path;
                        route.cluster = "api";
                      }
                    ];
                  }
                ];
              }
            ];
            clusters = [api];
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "envoy-egress";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: host: {
            networking.interfaces.eth1.ipv6.addresses = [
              {
                inherit (host) address;
                prefixLength = 64;
              }
            ];
            networking.firewall.filterForward = true;
          })
          hosts)
        {
          # Two applications that share the egress for different paths, and a
          # peer of the egress without a filter chain there. The stand-in API
          # runs outside the mesh.
          alpha = {
            system.services = {
              speech = {
                imports = [
                  top.self.modules.service.envoy-gateways
                  idle
                  (client {
                    path = "/v1/audio/speech";
                    key = "Bearer speech-key";
                  })
                ];
                idr.mesh.id = "777777777777";
                idr.envoy.gateways.api = peer egressId;
              };
              chat = {
                imports = [
                  top.self.modules.service.envoy-gateways
                  idle
                  (client {
                    path = "/v1/chat";
                    tls = true;
                  })
                  (client {
                    gateway = "partner";
                    hostname = partnerDomain;
                    path = "/v1/audio/speech";
                    key = "Bearer partner-key";
                  })
                ];
                idr.mesh.id = "888888888888";
                idr.envoy.gateways = {
                  api = peer egressId;
                  partner = peer partnerId;
                };
              };
              outsider = {
                imports = [top.self.modules.service.mesh idle];
                idr.mesh = {
                  id = "999999999999";
                  peers.${egressId}.psk = meshFixture.secret "psk";
                };
              };
            };
            networking.firewall.allowedTCPPorts = [443];
            services.nginx = {
              enable = true;
              virtualHosts.${domain} = {
                serverAliases = [partnerDomain];
                onlySSL = true;
                listen = [
                  {
                    addr = "[::]";
                    port = 443;
                    ssl = true;
                  }
                ];
                sslCertificate = "${pki}/api.pem";
                sslCertificateKey = "${pki}/api.key";
                locations = {
                  # Each answers with the credential it received.
                  "/v1/audio/speech".return = "200 \"speech:$http_authorization\"";
                  "/v1/chat".return = "200 \"chat:$http_authorization\"";
                };
              };
            };
          };
          # The egress role: its listener, and the applications' modules.
          beta = {nodes, ...}: {
            idr.network.physical.enable = true;
            system.services.egress = {
              imports = [
                top.self.modules.service.envoy
                nodes.alpha.system.services.speech.idr.envoy.gateways.api.module
                nodes.alpha.system.services.chat.idr.envoy.gateways.api.module
              ];
              idr.mesh = {
                id = egressId;
                # The outsider reaches the listener, where no filter chain
                # takes it.
                peers."999999999999" = {
                  psk = meshFixture.secret "psk";
                  inbound = [
                    {
                      proto = "tcp";
                      port = 80;
                    }
                  ];
                };
              };
              idr.network = internet;
              idr.envoy.resources.listeners = [
                httpListener
                {
                  name = "https";
                  listener_filters = [
                    {
                      name = "envoy.filters.listener.tls_inspector";
                      typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                    }
                  ];
                  address.socket_address = {
                    address = "::";
                    port_value = 443;
                  };
                }
              ];
              idr.envoy.caSecret = meshFixture.secret "egress-ca";
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            system.services.partner = {
              imports = [nodes.alpha.system.services.chat.idr.envoy.gateways.partner.module];
              idr.mesh = {
                id = partnerId;
              };
              idr.network = internet;
              idr.envoy.resources.listeners = [httpListener];
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            # The API's address is fixed in the cluster; these resolve nothing.
            idr.network.dns.nameservers = [hosts.alpha.address];
            systemd.tmpfiles.rules = ["C /run/mesh-test-secrets/egress-ca 0400 root root - ${guestPkgs.writeText "egress-ca" caSecret}"];
          };
        }
      ];

      testScript = ''
        ${meshFixture.script}
        import shlex

        domain = "${domain}"

        def call(service, path, host=domain, extra=""):
            return inside(
                f"curl --noproxy '*' --silent --show-error --connect-timeout 2 --max-time 4 {extra} http://{host}{path}",
                service,
            )

        def status(service, path):
            return call(service, path, extra="--output /dev/null --write-out '%{http_code}'")

        setup_mesh()
        # As when deployed together: chat's start waits for the egress's CA.
        alpha.succeed("systemctl start --no-block speech.service chat.service outsider.service")
        beta.succeed("systemctl start egress.service")
        for service in ["speech", "chat", "outsider"]:
            alpha.wait_for_unit(f"{service}.service", timeout=120)
            wait_registered(alpha, service)
        wait_registered(beta, "egress")

        with subtest("chat reaches two egress gateways over the same listener port"):
            beta.succeed("systemctl start partner.service")
            reply = alpha.wait_until_succeeds(call("chat", "/v1/audio/speech", host="${partnerDomain}", extra="--fail"), timeout=60)
            assert reply.strip() == "speech:Bearer partner-key", reply
            reply = alpha.wait_until_succeeds(call("chat", "/v1/chat", extra="--fail"), timeout=60)
            assert reply.strip() == "chat:", reply
            alpha.fail(inside("getent ahostsv6 ${partnerDomain}", "speech"))

        with subtest("each application reaches only its own routes, over TLS"):
            # The egress adds speech's key, also over one that speech sends.
            for service, path, extra, body in [
                ("speech", "/v1/audio/speech", "", "speech:Bearer speech-key"),
                ("speech", "/v1/audio/speech", "--header 'Authorization: Bearer forged'", "speech:Bearer speech-key"),
                ("chat", "/v1/chat", "", "chat:"),
            ]:
                reply = alpha.wait_until_succeeds(call(service, path, extra=f"--fail {extra}"), timeout=60)
                assert reply.strip() == body, (service, reply)
            for service, path in [("speech", "/v1/chat"), ("chat", "/v1/audio/speech")]:
                code = alpha.succeed(status(service, path)).strip()
                assert code == "404", (service, path, code)

        with subtest("a peer without a filter chain gets nothing"):
            alpha.fail(inside(f"getent ahostsv6 {domain}", "outsider"))
            # The egress accepts the connection, which no filter chain takes,
            # and closes it: curl sees an empty reply, or a reset when its
            # request arrived first.
            alpha.wait_until_succeeds(
                "if " + call("outsider", "/v1/chat", host="${egressId}.mesh", extra=f"--header 'Host: {domain}'")
                + "; then false; else case $? in 52|56) true;; *) false;; esac; fi",
                timeout=60,
            )

        shared = f"/var/lib/idr-mesh/shared/egress/{mesh_prefix.replace(':', '-')}-${egressId}/values/${egressId}/ca"

        def https(service):
            return inside(
                f"curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 https://{domain}/v1/chat",
                service,
            )

        def bundle(service):
            return inside("cat /etc/ssl/certs/ca-certificates.crt", service).replace("--net -- ", "-- ")

        def envoys():
            return beta.succeed("for p in $(pgrep -x envoy); do grep -qa -- --restart-epoch /proc/$p/cmdline 2>/dev/null && echo $p; done; true").split()

        # The same Envoys run, serving: a reload's validation has no epoch.
        def unchanged(running):
            retry(lambda _: envoys() == running, timeout_seconds=30)

        with subtest("an application reaches its TLS domains over HTTPS, trusting the egress's CA"):
            reply = alpha.wait_until_succeeds(https("chat"), timeout=90)
            assert reply.strip() == "chat:", reply
            # The second chain on the same listener serves the alias's certificate.
            reply = alpha.succeed(inside("curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 https://${alias}/v1/chat", "chat"))
            assert reply.strip() == "chat:", reply
            first = json.loads(beta.succeed(f"cat {shared}.json"))["value"]
            ca = first["certificates"][0]
            alpha.succeed(f"{bundle('chat')} | grep -F {shlex.quote(ca.splitlines()[1])} >/dev/null")
            # speech has no TLS domains, so it trusts only the system's certificates.
            alpha.succeed(f"cmp <({bundle('speech')}) /etc/ssl/certs/ca-certificates.crt")
            beta.succeed("systemctl is-active egress-certificates.timer", "jq -e .services.egress.reload /etc/idr-mesh/services.json")

        def https_with(certificates):
            return inside(
                f"curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 --cacert {certificates} https://{domain}/v1/chat",
                "chat",
            )

        with subtest("a new CA secret makes a new CA, which the previous one signs for applications that loaded only it"):
            running = envoys()
            # As an application that read its bundle once, before the new CA.
            alpha.succeed(f"{bundle('chat')} > /run/mesh-test-old-bundle.crt")
            beta.succeed(
                "printf %s ${rotatedSecret} > /run/mesh-test-secrets/egress-ca",
                "systemctl reload egress.service",
            )
            beta.wait_until_succeeds(f"test $(jq '.value.certificates | length' {shared}.json) = 2", timeout=60)
            value = json.loads(beta.succeed(f"cat {shared}.json"))["value"]
            assert value["certificates"][1] == ca and len(value["cross"]) == 1, value
            rotated = value["certificates"][0]
            for cert in [ca, rotated, value["cross"][0]["certificate"]]:
                expiry = beta.succeed(f"printf %s {shlex.quote(cert)} | ${lib.getExe guestPkgs.openssl} x509 -noout -enddate")
                assert expiry.strip() == "notAfter=Dec 31 23:59:59 9999 GMT", expiry
            alpha.succeed(f"printf %s '{rotated}' > /run/mesh-test-rotated.crt")
            # The egress issues with the new CA, and serves the cross-certificate.
            alpha.wait_until_succeeds(https_with("/run/mesh-test-rotated.crt"), timeout=60)
            alpha.succeed(https_with("/run/mesh-test-old-bundle.crt"), https("chat"))
            unchanged(running)
            # chat, which loaded only the previous CA, holds it back.
            chat = json.loads(alpha.succeed("idr-mesh status"))["workloads"]["chat"]
            held_back = ".workloads.egress | .holdouts == " + json.dumps({"ca": [f"{chat['service']}/{chat['instance']}"]}) + " and .unlisted == " + json.dumps({"ca": []})
            beta.wait_until_succeeds(f"idr-mesh status | jq -e {shlex.quote(held_back)}", timeout=60)
            metrics = beta.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
            assert 'idr_mesh_holdouts{workload="egress",service="${egressId}",value="ca"} 1' in metrics, metrics

        with subtest("once every application loaded the new CA, the previous one and its cross-certificate go"):
            # chat started before the new CA; a restart loads it.
            alpha.succeed("systemctl restart chat.service")
            beta.wait_until_succeeds(f"test $(jq '.value.certificates | length' {shared}.json) = 1", timeout=120)
            value = json.loads(beta.succeed(f"cat {shared}.json"))["value"]
            assert value["certificates"] == [rotated] and value["cross"] == [], value
            released = ".workloads.egress.holdouts == " + json.dumps({"ca": []})
            beta.wait_until_succeeds(f"idr-mesh status | jq -e {shlex.quote(released)}", timeout=60)
            alpha.wait_until_succeeds(f"! {bundle('chat')} | grep -qF '{ca.splitlines()[1]}'", timeout=60)
            alpha.wait_until_succeeds(https("chat"), timeout=60)
            # The egress no longer serves the cross-certificate.
            alpha.wait_until_fails(https_with("/run/mesh-test-old-bundle.crt"), timeout=60)

        with subtest("certificates follow a new shared CA, without a new Envoy"):
            alpha.succeed(admin + f"put {scope}${egressId}/shared/ca < ${replacementCa}/value.json")
            replacement = alpha.succeed("cat ${replacementCa}/ca.pem")
            alpha.wait_until_succeeds(f"{bundle('chat')} | grep -qF '{replacement.splitlines()[1]}'", timeout=60)
            alpha.fail(f"{bundle('chat')} | grep -F {shlex.quote(ca.splitlines()[1])} >/dev/null")
            alpha.wait_until_succeeds(https("chat"), timeout=60)
            unchanged(running)

        with subtest("the instances propose their CA again when etcd lost it, as after a restore"):
            before = json.loads(beta.succeed(f"cat {shared}.json"))["revision"]
            alpha.succeed(admin + f"del {scope}${egressId}/shared/ca")

            def proposed_again(_):
                stored = json.loads(alpha.succeed(admin + f"get {scope}${egressId}/shared/ca --write-out=json"))
                return any(kv["mod_revision"] > before for kv in stored.get("kvs", []))

            retry(proposed_again, timeout_seconds=60)
            beta.wait_until_succeeds(f"test $(jq .revision {shared}.json) -gt {before}", timeout=60)
            assert replacement.splitlines()[1] in json.loads(beta.succeed(f"cat {shared}.json"))["value"]["certificates"][0]
            alpha.wait_until_succeeds(https("chat"), timeout=60)
            unchanged(running)
            # Each instance adopted the shared CA, never a CA of its own.
            beta.fail("journalctl -u egress.service --grep 'opens no key'")

        with subtest("the instances propose their CA again when etcd went back to a value from before it"):
            alpha.succeed(f"printf %s {shlex.quote(json.dumps(first))} > /run/mesh-test-first.json")
            put = json.loads(alpha.succeed(admin + f"put {scope}${egressId}/shared/ca --write-out=json < /run/mesh-test-first.json"))

            # A value written after the older one.
            def restored(_):
                stored = json.loads(beta.succeed(f"cat {shared}.json"))
                value = stored["value"]
                return stored["revision"] > put["header"]["revision"] and value["certificates"][0].strip() == replacement.strip() and value["generation"] == 100

            retry(restored, timeout_seconds=60)
            alpha.wait_until_succeeds(https("chat"), timeout=60)
            beta.fail("journalctl -u egress.service --grep 'opens no key'")

        egress = json.loads(beta.succeed("idr-mesh status"))["workloads"]["egress"]
        instance = f"{egress['service']}/{egress['instance']}"

        # Whether the egress's own instance is among the holdouts or the unlisted.
        def holds_back(field, listed):
            query = f"(.workloads.egress.{field}[\"ca\"] // []) | any(.[]; . == {json.dumps(instance)}) == {json.dumps(listed)}"
            beta.wait_until_succeeds(f"idr-mesh status | jq -e {shlex.quote(query)}", timeout=60)

        with subtest("an egress that cannot open the current CA waits with an older one, then a newer passphrase rotates from it"):
            # As an application that read its bundle with only the replacement.
            alpha.succeed(f"{bundle('chat')} > /run/mesh-test-replacement-bundle.crt")
            lost = alpha.succeed("cat ${lostCa}/ca.pem")
            alpha.succeed(admin + f"put {scope}${egressId}/shared/ca < ${lostCa}/value.json")
            beta.wait_until_succeeds("journalctl -u egress.service --grep 'issuing with an older CA'", timeout=60)
            # It proposes nothing, and keeps issuing with the replacement.
            waited = json.loads(beta.succeed(f"cat {shared}.json"))
            assert waited["value"]["certificates"][0].strip() == lost.strip(), waited
            beta.succeed("sleep 5")
            assert json.loads(beta.succeed(f"cat {shared}.json"))["revision"] == waited["revision"]
            alpha.succeed(https("chat"), https_with("/run/mesh-test-replacement-bundle.crt"))
            holds_back("holdouts", True)
            holds_back("unlisted", False)
            beta.succeed(
                "printf %s ${thirdSecret} > /run/mesh-test-secrets/egress-ca",
                "systemctl reload egress.service",
            )
            beta.wait_until_succeeds(f"test $(jq '.value.certificates | length' {shared}.json) = 3", timeout=60)
            value = json.loads(beta.succeed(f"cat {shared}.json"))["value"]
            assert value["certificates"][1].strip() == lost.strip() and value["certificates"][2].strip() == replacement.strip(), value
            assert [link["signer"] for link in value["cross"]] == [2, 2] and len(value["keys"]) == 1 and value["generation"] == 102, value
            # The egress issues with the new CA, which the replacement signs for
            # an application that trusts only the replacement.
            alpha.succeed(f"printf %s {shlex.quote(value['certificates'][0])} > /run/mesh-test-third.crt")
            alpha.wait_until_succeeds(https_with("/run/mesh-test-third.crt"), timeout=60)
            alpha.wait_until_succeeds(https_with("/run/mesh-test-replacement-bundle.crt"), timeout=60)
            alpha.succeed(https("chat"))
            unchanged(running)

        with subtest("an egress that opens no listed CA shows as unlisted until it gets the passphrase"):
            alpha.succeed(admin + f"put {scope}${egressId}/shared/ca < ${unrelatedCa}/value.json")
            beta.wait_until_succeeds("journalctl -u egress.service --grep 'holds none of its CAs'", timeout=60)
            holds_back("unlisted", True)
            metrics = beta.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
            # The egress, and chat, which loaded none of its CAs either.
            assert 'idr_mesh_unlisted{workload="egress",service="${egressId}",value="ca"} 2' in metrics, metrics
            unrelated = alpha.succeed("cat ${unrelatedCa}/ca.pem")
            alpha.wait_until_succeeds(f"{bundle('chat')} | grep -qF '{unrelated.splitlines()[1]}'", timeout=60)
            alpha.fail(https("chat"))
            beta.succeed(
                "printf %s ${unrelatedSecret} > /run/mesh-test-secrets/egress-ca",
                "systemctl reload egress.service",
            )
            holds_back("unlisted", False)
            alpha.wait_until_succeeds(https("chat"), timeout=60)
            unchanged(running)
      '';
    });
  };
}
