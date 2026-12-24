# Builders that no balancer can reach: they connect to every balancer of the
# farm and receive their builds through those tunnels, each the only builder
# of a feature, one known by its certificate's SPIFFE ID and one by its
# common name. alpha runs etcd, the cache and a balancer whose clients have
# certificates of an authority; delta another balancer of the same service,
# whose clients have SPIFFE IDs; each machine is the client of the other's
# balancer. beta is the scheduler, which also builds; gamma has the tunnelled
# builders, which are no peers of anyone.
top: {lib, ...}: {
  # The machines, and what they build, are Linux's.
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      checks.nix-grpc-store-tunnel = pkgs.testers.runNixOSTest ({
        grpcFixture,
        nodes,
        ...
      }: let
        inherit (grpcFixture) pki file hosts cacheSigning meshMachine;
        inherit (grpcFixture.cache) apiToken cacheUrl niks3Url netrc;
        nodeId = "aaaaaaaaaaaa";
        gatewayId = "cccccccccccc";
        issuer = "https://${hosts.alpha}:8443";
        oidc.providers.farm = {
          inherit issuer;
          audience = "farm";
          bound_subject = ["token-client"];
          scopes = ["write"];
        };
        secret = text: {exec = "printf %s ${lib.escapeShellArg text}";};
        niks3 = {
          url = niks3Url;
          inherit cacheUrl;
          publicKeys = [cacheSigning.public];
          tokenFile = secret apiToken;
          netrcFile = secret netrc;
          pushFlags = ["--retry-timeout" "5s"];
        };
        serverTls = {
          certFile = file "farm.pem";
          keyFile = file "farm.key";
        };
        # The tunnelled builders' names, which the scheduler admits and gives
        # the balancers.
        tunnelIdentities = {
          names = ["worker-*"];
          spiffeId = "spiffe://tunnel.test/farm/worker/";
        };
        clientRules = {
          ci = {
            priority = 10;
            cn = "ci-*";
            role = "trusted";
          };
          dev = {
            priority = 20;
            cn = "dev-*";
            role = "write";
          };
          clients = {
            priority = 30;
            cn = "spiffe://clients.test/*";
            role = "write";
          };
        };
        cacheAccess = extra: {
          dns.upstream = "physical";
          links.physical.routes = top.idr-lib.uplinkRoutes (
            grpcFixture.cache.access
            // {
              issuer = {
                proto = "tcp";
                port = 8443;
                destinations = [hosts.alpha];
              };
            }
            // extra
          );
        };
        # A gateway of the farm, on alpha and on delta, each with clients of
        # its own kind at a listener of the farm's own; clients with tokens
        # come by its HTTPS listener.
        gateway = clientAddress: clientTls: {
          system.services.farm-gateway = {config, ...}: {
            imports = [(grpcFixture.ingress gatewayId [nodes.beta.system.services.node.idr.nix-grpc-store.farm.module])];
            idr.secrets.gateway-ca = secret "public-test-gateway-ca-passphrase";
            idr.mesh.tls.caSecret = config.idr.secrets.gateway-ca;
            idr.nix-grpc-store-farm.main = {
              listeners.clients = {
                port = 50051;
                sources = [clientAddress];
                tls = serverTls // clientTls;
              };
              # The builders' names come from the scheduler's module.
              tunnel = {
                port = 9443;
                nodesPort = 50053;
                sources = [hosts.gamma];
                tls =
                  serverTls
                  // {
                    upstream = {
                      caFile = "${pki}/tunnel-ca.pem";
                      certFile = file "tunnel-gateway.pem";
                      keyFile = file "tunnel-gateway.key";
                    };
                  };
                threads = 2;
              };
              healthCheckInterval = "1s";
            };
          };
        };
        # A tunnelled builder of gamma.
        tunnelled = id: certificate: {config, ...}: {
          imports = [top.self.modules.service.nix-grpc-store];
          idr.network = cacheAccess {
            balancer = {
              proto = "tcp";
              port = 9443;
              destinations = [hosts.alpha hosts.delta];
            };
            scheduler = {
              proto = "tcp";
              port = 50053;
              destinations = [hosts.alpha hosts.delta];
            };
          };
          idr.mesh = {
            inherit id;
          };
          idr.nix-grpc-store = {
            roles = ["builder"];
            tls = {
              certFile = file "${certificate}.pem";
              keyFile = file "${certificate}.key";
              clientSpiffeBundlesFile = "${pki}/tunnel-bundle.json";
            };
            trustedProxies = ["spiffe://tunnel.test/gateway"];
            accessRules = clientRules;
            scheduler = "farm.test:50053";
            tunnel = {
              balancers = ["farm.test:9443"];
              count = 2;
            };
            inherit niks3 oidc;
          };
          # The test starts it.
          systemd.service.wantedBy = lib.mkOverride 900 [];
        };
      in {
        imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
        name = "nix-grpc-store-tunnel";
        # The nodes and builders reach the cache through the uplink, by
        # the addresses of /etc/hosts, which a workload reads first. The node
        # on beta could not reach the fixture's name server there: the check
        # names alpha, where none answers, so that other names fail at once.
        defaults = {
          environment.systemPackages = [pkgs.netcat];
          networking.hosts.${hosts.alpha} = ["niks3.test" "cache.test" "s3.test"];
          networking.nameservers = lib.mkForce [];
          idr.network.dns.nameservers = lib.mkForce [hosts.alpha];
        };

        nodes.alpha = {
          imports = [
            grpcFixture.cache.module
            (grpcFixture.idpAt issuer)
            (gateway hosts.delta {clientCaFile = "${pki}/client-ca.pem";})
          ];
          virtualisation.memorySize = lib.mkOverride 55 3072;
          idr.nix-grpc-store.client.enable = true;
        };
        nodes.delta = {
          imports = [
            (meshMachine "delta")
            (gateway hosts.alpha {clientSpiffeBundlesFile = "${pki}/client-bundle.json";})
          ];
          idr.nix-grpc-store.client.enable = true;
        };

        # The scheduler, which also builds what needs no tunnel, as the only
        # builder of a feature of its own.
        nodes.beta = {
          nix.settings.system-features = ["dialled"];
          nix.settings.substituters = lib.mkForce [cacheUrl];
          system.services.node = {config, ...}: {
            imports = [top.self.modules.service.nix-grpc-store];
            idr.secrets.node-ca = secret "public-test-node-ca-passphrase";
            idr.network = cacheAccess {};
            idr.mesh = {
              id = nodeId;
              tls.caSecret = config.idr.secrets.node-ca;
            };
            idr.envoy.gateways.farm = {
              id = gatewayId;
              psk = secret "zmVM+P6l3S8Pf7mZ2JtE0Hk1zH2xq3l8m8d0p5F5v7g=";
            };
            idr.nix-grpc-store = {
              tls.mesh.enable = true;
              farm = {
                gateway = "farm";
                name = "main";
                # By the gateways' addresses, as the test's clients name them.
                domains = [hosts.alpha hosts.delta];
                tunnel = tunnelIdentities;
              };
              accessRules = clientRules;
              inherit niks3 oidc;
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
        };

        # Behind tunnels: they reach the balancers, which cannot reach them.
        # One builds with the machine's nix-daemon, the other with one with a
        # store of its own, each the only builder of a feature.
        nodes.gamma = {
          imports = [(meshMachine "gamma")];
          virtualisation.memorySize = lib.mkOverride 55 2048;
          # Room for the builder's default minFree on named-builds' root, in a
          # sparse image.
          virtualisation.diskSize = 16 * 1024;
          nix.settings.system-features = ["remote"];
          nix.settings.substituters = lib.mkForce [cacheUrl];
          networking.hosts.${hosts.delta} = ["farm.test"];
          system.services = {
            node = tunnelled "bbbbbbbbbbbb" "tunnel-builder";
            named = {
              imports = [(tunnelled "dddddddddddd" "tunnel-named")];
              idr.nix-grpc-store.backend.daemon = "named-builds";
            };
            named-builds = {
              imports = [top.self.modules.service.nix-daemon];
              idr.network = cacheAccess {};
              idr.mesh = {
                id = "eeeeeeeeeeee";
              };
              idr.nix-daemon.root = "/srv/named-builds";
              idr.nix-daemon.settings.system-features = ["named"];
            };
          };
        };

        testScript =
          grpcFixture.script
          + ''
            q = shlex.quote
            balancers = {"alpha": "${hosts.alpha}:50051", "delta": "${hosts.delta}:50051"}
            NAMED = "${nodes.gamma.system.services.named-builds.idr.nix-daemon.store}"
            remote = "--arg features '[\"remote\"]'"
            named = "--arg features '[\"named\"]'"
            dialled = "--arg features '[\"dialled\"]'"

            # alpha's clients have certificates of the client authority,
            # delta's SPIFFE IDs.
            def through(balancer, certificate=None, **extra):
                return grpc(balancers[balancer], certificate or ("dev" if balancer == "alpha" else "spiffe-client"), extra=dict({"restart-grace": "60"}, **extra))

            # A machine's published ports are for the others.
            def client(balancer):
                return delta if balancer == "alpha" else alpha

            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_for_unit("niks3.service")
            alpha.wait_for_unit("test-idp.service")
            # Deployed together: the balancers wait for the node's authority.
            for machine in [alpha, delta]:
                machine.succeed("systemctl start --no-block farm-gateway.service")
            beta.succeed("systemctl start node.service")
            beta.wait_until_succeeds("nix-grpc-store-ops status node | jq -e '.[0].scheduler == \"serving\"'", timeout=120)
            for machine in [alpha, delta]:
                machine.wait_for_unit("farm-gateway.service")

            with subtest("the published client and builder ports admit separate sources"):
                probe = "nc -z -w 2 ${hosts.alpha}"
                delta.succeed(f"{probe} 50051")
                for port in [9443, 50053]:
                    gamma.succeed(f"{probe} {port}")
                    delta.fail(f"{probe} {port}")
                gamma.fail(f"{probe} 50051")

            # The builds' coreutils, which the named builder's store lacks.
            gamma.wait_until_succeeds(nix("store", "info", "--store", q(NAMED)), timeout=120)
            gamma.succeed(nix("copy", "--no-check-sigs", "--to", q(NAMED), "${nodes.gamma.nixpkgs.pkgs.coreutils}"))
            gamma.succeed("systemctl start node.service named.service")
            for unit in ["node", "named"]:
                gamma.wait_until_succeeds(f"journalctl -u {unit} | grep -q scheduler_connected", timeout=120)

            with subtest("builds of each feature reach their tunnelled builder through each balancer"):
                for balancer in balancers:
                    out = build(client(balancer), through(balancer), f"--argstr name tunnelled-{balancer} {remote}")
                    gamma.succeed(f"test -e {out}")
                # Known by its SPIFFE ID, and by its common name.
                gamma.succeed("journalctl -u node | grep -q 'method=BuildDerivation'")
                out = build(delta, through("alpha"), f"--argstr name by-name {named}")
                gamma.succeed(f"test -e ${nodes.gamma.system.services.named-builds.idr.nix-daemon.root}{out}")
                gamma.fail(f"test -e {out}")
                gamma.succeed("journalctl -u named | grep -q 'method=BuildDerivation'")
                # Others go to the builder that the balancers dial.
                out = build(delta, through("alpha"), f"--argstr name dialled {dialled}")
                beta.succeed(f"test -e {out}")

            with subtest("the SPIFFE listener and the HTTPS listener share the farm's tunnelled workers"):
                client_token = mint(alpha, "/root/farm-client.token", issuer="${issuer}", sub="token-client", aud="farm")
                spiffe_port = grpc(balancers["delta"], token=client_token, extra={"connect-timeout": "0", "restart-grace": "0"})
                refused(alpha, nix("store", "info", "--store", q(spiffe_port)))
                token_port = grpc("${hosts.delta}", token=client_token, extra={"restart-grace": "60"})
                out = build(alpha, token_port, f"--argstr name token-through-tunnel {remote}")
                gamma.succeed(f"grep -q token-through-tunnel {out}")

            with subtest("only certificates that the farm names open a tunnel"):
                def opens(certificate, name):
                    request = "\\r\\n".join([
                        "GET /reverse_connections/request HTTP/1.1", "host: farm.test",
                        f"x-envoy-reverse-tunnel-node-id: {name}/probe", "x-envoy-reverse-tunnel-cluster-id: probe",
                        f"x-envoy-reverse-tunnel-tenant-id: {name}", "x-envoy-reverse-tunnel-upstream-cluster-name: probe",
                        "x-nix-instance: probe", "content-length: 0", "", ""])
                    out = gamma.succeed(f"printf '{request}' | timeout 5 openssl s_client -connect ${hosts.alpha}:9443 -alpn nix-tunnel -cert /run/test-pki/{certificate}.pem -key /run/test-pki/{certificate}.key -quiet -ign_eof 2>&1 || true")
                    return "HTTP/1.1 200" in out
                assert opens("tunnel-builder", "remote-1")
                assert opens("tunnel-named", "worker-2")
                # Of the tunnels' authority, by a name that the farm does not list.
                assert not opens("tunnel-stranger", "stranger-1")
                # Of another authority.
                assert not opens("dev", "dev-alice")

            with subtest("clients are known by their certificates' names or SPIFFE IDs, never as the farm's own"):
                # delta's clients by SPIFFE ID, which the nodes' rules know.
                out = build(alpha, through("delta"), f"--argstr name by-spiffe-id {dialled}")
                beta.succeed(f"test -e {out}")
                # A builder's name, from the client authority, and a builder's
                # SPIFFE ID, of a trust domain that delta takes from clients.
                for balancer, certificate in [("alpha", "impostor"), ("delta", "tunnel-builder")]:
                    out = refused(client(balancer), nix("store", "info", "--store", q(through(balancer, certificate, **{"connect-timeout": "5", "restart-grace": "0"}))))
                    assert "may not name the farm" in out or "PERMISSION_DENIED" in out, out

            with subtest("the tunnels come back after a balancer restarts, and after the builder does"):
                alpha.succeed("systemctl restart farm-gateway.service")
                out = build(delta, through("alpha"), f"--argstr name after-balancer {remote}")
                gamma.succeed(f"test -e {out}")
                gamma.succeed("systemctl restart node.service")
                out = build(client("delta"), through("delta"), f"--argstr name after-builder {remote}")
                gamma.succeed(f"test -e {out}")
          '';
      });
    };
}
