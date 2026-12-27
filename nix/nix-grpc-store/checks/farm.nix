# A farm: two nodes that both build and may schedule, one active scheduler
# among them by niks3's lock, the balancer in front, and a niks3 cache whose
# reads need credentials, and that the nodes write to by tokens of their own.
# The balancer and the nodes know each other by the mesh alone, and clients
# by their tokens, which Authelia issues to them as its clients. alpha runs
# etcd, the cache, Authelia and the ingress that serves it and balances the
# farm, and a public origin; beta and gamma are the nodes, beta also the
# issuer of the nodes' tokens for niks3, gamma behind a nix-daemon with a store of its own, whose
# fixed-output builds download through the egress's forward proxy; delta is
# CI, with the build hook, and a developer, with direct builds, and runs the
# egress.
top: {lib, ...}: {
  # The machines, and what they build, are Linux's.
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      checks.nix-grpc-store-farm = pkgs.testers.runNixOSTest ({
        grpcFixture,
        nodes,
        ...
      }: let
        inherit (grpcFixture) hosts cacheSigning meshMachine;
        system = pkgs.stdenv.hostPlatform.system;
        nodeId = "aaaaaaaaaaaa";
        gatewayId = "cccccccccccc";
        ciId = "dddddddddddd";
        authId = "eeeeeeeeeeee";
        egressId = "ffffffffffff";
        hostId = "abababababab";
        buildsId = "bcbcbcbcbcbc";
        # A public origin on alpha, which only the forward proxy reaches.
        public4 = "93.184.216.34";
        fixedText = "fixed output\n";
        fixed = pkgs.writeText "fixed" fixedText;
        issuer = "https://auth.example.test";
        farm = "farm.example.test";
        # Authelia's test credentials: its CA and certificate for
        # *.example.test, its keys, and the secret that the clients share.
        authFixtures = import ../../authelia/checks/fixtures.nix {inherit pkgs;};
        authFile = name: {
          exec = "cat ${authFixtures}/${name}";
          secrets = {};
        };
        # A client of its own for each caller, with the client credentials
        # grant; the farm's rules tell them by their names.
        client = id: extra:
          {
            client_id = id;
            grant_types = ["client_credentials"];
            audience = ["farm"];
            requested_audience_mode = "implicit";
            access_token_signed_response_alg = "RS256";
            token_endpoint_auth_method = "client_secret_basic";
          }
          // extra;
        inherit (grpcFixture.cache) cacheUrl niks3Url reader;
        secret = text: {exec = "printf %s ${lib.escapeShellArg text}";};
        # The issuer of the nodes' tokens for niks3, on beta, which niks3 on
        # alpha reaches: alpha's own programs do not reach Authelia, behind
        # alpha's ingress.
        niks3Issuer = grpcFixture.issuer;
        niks3Oidc = pkgs.writeText "niks3-oidc.json" (builtins.toJSON {
          providers.farm = {
            issuer = niks3Issuer;
            jwks_url = "${niks3Issuer}/jwks";
            audience = "niks3";
            rules = [
              {
                bound_claims.client_id = ["farm-node"];
                scopes = ["write"];
              }
            ];
          };
        });
        # A farm's node: it builds, and may schedule.
        node = daemon: {
          imports = [top.self.modules.nixos.oidc-tokens];
          system.services.node = {config, ...}: {
            imports = with top.self.modules.service; [nix-grpc-store oidc-tokens];
            # Its token for niks3, from the issuer through the egress.
            idr.oidc-tokens.niks3 = {
              issuer = niks3Issuer;
              clientId = "farm-node";
              clientSecret = secret "farm-node-secret";
              parameters.audience = "niks3";
              egress = "outbound";
              files.token.template = "$ACCESS_TOKEN";
            };
            idr.mesh = {
              id = nodeId;
              # The issuer's name leads to the ingress.
              peers.${gatewayId}.names = ["auth.example.test"];
            };
            idr.envoy.gateways = {
              public = {
                id = gatewayId;
                psk = secret "zmVM+P6l3S8Pf7mZ2JtE0Hk1zH2xq3l8m8d0p5F5v7g=";
              };
              # niks3's API and the cache, which the node finds in its
              # settings, and the S3 endpoint that niks3 sends uploads to.
              outbound = {
                id = egressId;
                psk = secret "0b1HQe/5w0bJ2Ywp0Jx2YHnqC8l3Yp1bU2pXq6m7c3E=";
                egress.hosts = ["s3.test:9000"];
              };
            };
            idr.nix-grpc-store = {
              egress = "outbound";
              farm = {
                gateway = "public";
                name = "main";
                domains = [farm];
                meshClients = {
                  port = 50061;
                  services = [ciId];
                };
              };
              oidc.providers.farm = {
                inherit issuer;
                audience = "farm";
                rules = [
                  {
                    bound_claims.client_id = ["ci-*"];
                    scopes = ["admin"];
                  }
                  {
                    bound_claims.client_id = ["dev-*"];
                    scopes = ["write"];
                  }
                ];
              };
              niks3 = {
                url = niks3Url;
                inherit cacheUrl;
                publicKeys = [cacheSigning.public];
                tokenFile = config.idr.oidc-tokens.niks3.files.token;
                cacheCredentials = {
                  inherit (reader) user;
                  password = secret reader.password;
                };
                pushFlags = ["--retry-timeout" "5s"];
              };
              backend.daemon = daemon;
              # Behind a daemon of its own, as many as that daemon's max-jobs.
              maxJobs = lib.mkIf (daemon == null) 2;
              metricsListen = "[::]:9464";
            };
            # The test starts the nodes, in its order.
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
          # The fixture leaves out every other substituter.
          nix.settings.substituters = lib.mkForce [cacheUrl];
          virtualisation.memorySize = lib.mkOverride 55 1536;
        };
      in {
        imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
        name = "nix-grpc-store-farm";
        defaults = {
          security.pki.certificateFiles = ["${authFixtures}/ca.pem"];
        };

        nodes.alpha = {
          virtualisation.memorySize = lib.mkOverride 55 3072;
          # The ingress role, whose HTTPS listener serves Authelia and the
          # farm.
          system.services.farm-gateway = {config, ...}: {
            imports = [
              (grpcFixture.ingress gatewayId [
                nodes.beta.system.services.node.idr.nix-grpc-store.farm.module
                nodes.alpha.system.services.auth.idr.envoy.gateways.public.module
              ])
            ];
            idr.secrets = {
              site-cert = lib.mkForce (authFile "wildcard.pem");
              site-key = lib.mkForce (authFile "wildcard.pem");
            };
            # The nodes reach the issuer here. Delta's host and CI access
            # the farm with separate mesh identities.
            idr.mesh.peers = lib.mkMerge [
              (lib.genAttrs [nodeId hostId] (_: {
                inbound.https = {
                  proto = "tcp";
                  port = 443;
                };
              }))
              {
                ${ciId}.psk = secret "Ju9LWIXXFv+NqeYQSeqy88vS/0sz0zQi3+jXbJQuugc=";
                ${hostId}.psk = secret "uY5c0b2bT3W2bq7v3q9bQ8b7xkK7nO2V3mQ4cP0aZ1E=";
              }
            ];
            idr.nix-grpc-store-farm.main = {
              healthCheckInterval = "1s";
              accessLog = true;
            };
          };

          # The issuer, as the Authelia guide configures it.
          system.services.auth = {config, ...}: {
            imports = [
              top.self.modules.service.authelia
              (import ../../authelia/checks/examples.nix {
                secret = name:
                  authFile ({
                      users = "users.yml";
                      oidc-jwk = "oidc-jwk.pem";
                    }
                    .${
                      name
                    }
                    or name);
              }).oidc
            ];
            idr.mesh.id = authId;
            idr.secrets.client-digest = authFile "tester-client-digest";
            idr.envoy.gateways.public = {
              id = gatewayId;
              psk = secret "zmVM+P6l3S8Pf7mZ2JtE0Hk1zH2xq3l8m8d0p5F5v7g=";
              ingress = {};
            };
            idr.authelia.settings.identity_providers.oidc = {
              # The machine's tokens last less than a minute, so that it
              # gets the next ones during the test.
              lifespans.custom.brief.access_token = "45 seconds";
              clients =
                map (entry: client entry.id ({client_secret = config.idr.secrets.client-digest;} // entry.extra))
                [
                  {
                    id = "ci-1";
                    extra.lifespan = "brief";
                  }
                  {
                    id = "dev-1";
                    extra = {};
                  }
                  {
                    id = "stranger";
                    extra = {};
                  }
                ];
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };

          imports = [grpcFixture.cache.module];
          # The nodes write by their tokens.
          systemd.services.niks3.environment.NIKS3_OIDC_CONFIG = niks3Oidc;
          networking.interfaces.eth1.ipv4.addresses = [
            {
              address = public4;
              prefixLength = 32;
            }
          ];
          networking.firewall.allowedTCPPorts = [80];
          services.nginx.virtualHosts.files = {
            listen = [
              {
                addr = public4;
                port = 80;
              }
            ];
            locations."= /fixed".alias = fixed;
          };
        };

        nodes.beta = {
          imports = [(node null) grpcFixture.idp];
          # The issuer and the farm, on alpha, which the workloads reach by
          # the mesh.
          services.dnsmasq.settings.host-record = map (name: "${name},${hosts.alpha}") ["auth.example.test" farm] ++ ["files.example.test,${public4}"];
        };
        nodes.gamma = {
          imports = [(meshMachine "gamma") (node "farm-builds")];
          specialisation.reassign.configuration.system.services.farm-builds.idr.nix-daemon.idSlot = 0;
          specialisation.undersized.configuration = {
            idr.nix-daemon.buildSlots = 1;
            system.services.farm-builds.idr.nix-daemon.settings.max-jobs = lib.mkForce "auto";
          };
          specialisation.grown.configuration.system.services.farm-builds.idr.nix-daemon.settings.max-jobs = lib.mkForce 3;
          # The machine's own daemon runs as root and can use these, farm-builds
          # cannot.
          nix.settings = {
            experimental-features = ["cgroups"];
            use-cgroups = true;
            build-dir = "/var/lib/machine-builds";
          };
          # Room for the builder's default minFree on the daemon's root, in a
          # sparse image.
          virtualisation.diskSize = 16 * 1024;
          # The node's nix-daemon, as the guide's.
          system.services.farm-builds = {
            imports = [top.self.modules.service.nix-daemon];
            idr.mesh.id = buildsId;
            idr.nix-daemon.root = "/srv/farm-builds";
            idr.envoy.gateways.outbound = {
              id = egressId;
              psk = secret "wUopg93JRHt3N6inrD4K7N2LJMs0bQ/vq2iK52NaGj0=";
              egress.forwardProxies.downloads = {
                allowPublic = true;
                # The origin's.
                allowHttp = true;
              };
            };
            idr.nix-daemon = {
              egress = "outbound";
              forwardProxy = "downloads";
              settings = {
                max-jobs = 2;
                extra-system-features = ["gamma"];
              };
            };
          };
        };

        nodes.delta = {config, ...}: {
          imports = [(meshMachine "delta") top.self.modules.nixos.oidc-tokens];
          system.services.ci = grpcFixture.meshClient ciId nodes.alpha.system.services.farm-gateway.idr.mesh.peers.${ciId}.module;
          # The machine's programs reach the issuer and the farm by name.
          system.services.host = {
            imports = [top.self.modules.service.mesh];
            idr.mesh.id = hostId;
          };
          idr.network.namespaces.root.links.host.proxies = lib.genAttrs ["auth.example.test" farm] (host: {
            inherit host;
            port = 443;
          });
          system.services.host.idr.mesh.peers.${gatewayId} = {
            psk = secret "uY5c0b2bT3W2bq7v3q9bQ8b7xkK7nO2V3mQ4cP0aZ1E=";
            names = ["auth.example.test" farm];
          };
          # The egress of the farm's nodes, which reaches the cache, and of
          # gamma's nix-daemon, which reaches the cache and the origin.
          system.services.egress = {
            imports = [
              top.self.modules.service.envoy
              nodes.beta.system.services.node.idr.envoy.gateways.outbound.module
              nodes.gamma.system.services.farm-builds.idr.envoy.gateways.outbound.module
            ];
            idr.mesh.id = egressId;
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes (grpcFixture.issuerRoutes // grpcFixture.cache.access);
            idr.forwardProxy.enable = true;
          };
          networking.interfaces.eth1.ipv4.routes = [
            {
              address = public4;
              prefixLength = 32;
              via = hosts.alpha;
            }
          ];
          # The machine's own token, for its nix-daemon's build hook.
          idr.oidc-tokens.ci = {
            inherit issuer;
            clientId = "ci-1";
            clientSecret = authFile "tester-client-secret";
            files.token.template = "$ACCESS_TOKEN";
          };
          idr.nix-grpc-store.client = {
            enable = true;
            profiles.farm = {
              address = farm;
              parameters = {
                token-file = config.idr.oidc-tokens.ci.files.token.path;
                restart-grace = 30;
              };
            };
            buildMachines.farm = {
              profile = "farm";
              systems = [system];
              maxJobs = 8;
            };
          };
        };

        testScript =
          grpcFixture.script
          + ''
            import os, re, time

            # Without a port, a client connects to 443.
            FARM = "${farm}"
            ADMIN = "curl --silent --unix-socket /run/idr-envoy-farm-gateway/admin http://envoy"
            HEALTHY_BUILDERS = ADMIN + "/clusters | grep -c '^nix-grpc-main-${system}::.*::health_flags::healthy$' || true"
            q = shlex.quote
            dev = grpc(FARM, token="/root/tokens/dev-1", extra={"restart-grace": "30"})
            nodes = [beta, gamma]
            # gamma's nix-daemon, with a store of its own.
            BUILDS = "${nodes.gamma.system.services.farm-builds.idr.nix-daemon.store}"
            BUILDS_ROOT = "${nodes.gamma.system.services.farm-builds.idr.nix-daemon.root}"

            # Whether a node's store has a path: gamma's builds are in its
            # nix-daemon's store alone, never in the machine's.
            def has(machine, out):
                if machine == gamma:
                    gamma.fail(f"test -e {out}")
                    return gamma.execute(f"test -e {BUILDS_ROOT}{out}")[0] == 0
                return machine.execute(f"test -e {out}")[0] == 0

            def scheduling(machine):
                if machine.execute("systemctl is-active node")[0] != 0:
                    return False
                return json.loads(machine.succeed("nix-grpc-store-ops status node"))[0]["scheduler"] == "serving"

            def leader():
                serving = [m for m in nodes if scheduling(m)]
                assert len(serving) <= 1, [m.name for m in serving]
                return serving[0] if serving else None

            def builders(count):
                alpha.wait_until_succeeds(f"test \"$({HEALTHY_BUILDERS})\" = {count}", timeout=90)

            def worker_name(machine):
                name = json.loads(machine.succeed("cat /var/lib/idr-mesh-names/node.json"))["state"]
                status = json.loads(machine.succeed("nix-grpc-store-ops status node"))[0]
                assert f'worker="{name}"' in status["version"], status
                return name

            def mesh_address(machine):
                out = machine.succeed("nsenter --target $(systemctl show node -P MainPID) --net ip -json -6 address show dev idr-mesh")
                return [a["local"] for i in json.loads(out) for a in i["addr_info"] if a["scope"] == "global" and a["prefixlen"] == 128][0]

            # Starts a build on delta; returns the node that runs it.
            def background(name, sleep, args=""):
                spawn(delta, name, nix('build', '--store', q(dev), '--eval-store', 'auto', '--impure', '-f', DERIVATIONS, f'--argstr name {name} --arg sleep {sleep}', args, '--no-link', '--print-out-paths'))
                for _ in range(90):
                    for machine in nodes:
                        if machine.execute(f"pgrep -f '[e]cho {name} '")[0] == 0:
                            return machine
                    time.sleep(1)
                raise Exception(f"{name} runs nowhere")

            def finished(name):
                status, output = spawned(delta, name)
                assert status == 0, output
                return output.strip().splitlines()[-1]

            def published(out):
                narinfo = alpha.succeed(f"curl --silent --fail http://127.0.0.1:5751/$(basename {out} | cut -d- -f1).narinfo")
                assert "Sig: farm-test-1:" in narinfo, narinfo

            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_for_unit("niks3.service")
            alpha.succeed("systemctl start farm-gateway.service auth.service")
            delta.wait_until_succeeds("curl --silent --fail ${issuer}/.well-known/openid-configuration > /dev/null", timeout=120)

            # A token that Authelia gives a client for its secret.
            def issue(client):
                path = f"/root/tokens/{client}"
                delta.succeed(
                    "mkdir -p /root/tokens && curl --silent --fail --user " + client + ":$(cat ${authFixtures}/tester-client-secret) "
                    + f"--data grant_type=client_credentials ${issuer}/api/oidc/token | jq --exit-status --raw-output .access_token > {path}"
                )
                return path

            # A developer's token, which lasts an hour. The machine keeps
            # its own, which the build hook presents.
            issue("dev-1")
            MACHINE = "${nodes.delta.idr.oidc-tokens.ci.files.token.path}"
            delta.wait_until_succeeds(f"test -s {MACHINE}", timeout=60)
            first = delta.succeed(f"cat {MACHINE}")
            beta.succeed("systemctl start node.service")
            beta.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/node", timeout=120)
            alpha.wait_for_unit("farm-gateway.service")

            with subtest("a node becomes the scheduler, and the balancer finds its builder"):
                beta.wait_until_succeeds("nix-grpc-store-ops status node | jq -e '.[0].scheduler == \"serving\"'", timeout=90)
                alpha.wait_until_succeeds(ADMIN + "/clusters | grep -q '^nix-grpc-main-sched::.*::health_flags::healthy$'", timeout=60)
                builders(1)

            with subtest("a node's token of its own, from the issuer through the egress, writes to niks3 and no more"):
                token = beta.succeed("cat ${nodes.beta.system.services.node.idr.oidc-tokens.niks3.files.token.path}").strip()
                bearer = f"-H 'authorization: Bearer {token}'"
                alpha.succeed(f"curl --silent --fail {bearer} ${niks3Url}/api/pins")
                refused(alpha, f"curl --silent --show-error --fail -X DELETE {bearer} '${niks3Url}/api/closures?older-than=1h'", "403")

            with subtest("a fixed-output build of gamma's nix-daemon downloads through the forward proxy"):
                gamma.wait_until_succeeds(nix("store", "info", "--store", q(BUILDS)), timeout=120)
                assert 55000 <= int(gamma.succeed(f"stat -c %u {BUILDS_ROOT}/nix/store")) <= 59999
                store_gid, client_gid = map(int, gamma.succeed(f"stat -c %g {BUILDS_ROOT}/nix/store /run/nix-daemons/farm-builds/socket").split())
                assert store_gid != client_gid and all(55000 <= g <= 59999 for g in [store_gid, client_gid])
                expression = 'import <nix/fetchurl.nix> {url = "http://files.example.test/fixed"; sha256 = "${builtins.hashString "sha256" fixedText}";}'
                path = gamma.succeed(nix("build", "--store", q(BUILDS), "--impure", "--expr", q(expression), "--no-link", "--print-out-paths")).strip()
                assert has(gamma, path)
                gamma.succeed(f"grep -q 'fixed output' {BUILDS_ROOT}{path}")
                # The builds' coreutils, which that store lacks.
                gamma.succeed(nix("copy", "--no-check-sigs", "--to", q(BUILDS), "${nodes.gamma.nixpkgs.pkgs.coreutils}"))

            with subtest("auto needs enough build IDs for the target's CPUs"):
                original_pid = gamma.succeed("systemctl show -P MainPID farm-builds")
                refused(gamma, "/run/booted-system/specialisation/undersized/bin/switch-to-configuration test",
                        "max-jobs = auto", "idr.nix-daemon.buildSlots")
                assert gamma.succeed("systemctl show -P MainPID farm-builds") == original_pid

            with subtest("a build survives a daemon restart and blocks reassignment of its IDs"):
                ranges = "grep '^nixd-farm-builds:' /etc/subuid /etc/subgid"
                original = gamma.succeed(ranges)
                spawn(gamma, "held", nix("build", "--store", q(BUILDS), "--impure", "-f", DERIVATIONS,
                                         "--argstr name held --arg sleep 12 --no-link --print-out-paths"))
                gamma.wait_until_succeeds("pgrep -f '[e]cho held '", timeout=30)
                gamma.succeed("systemctl restart farm-builds.service")
                refused(gamma, "/run/booted-system/specialisation/reassign/bin/switch-to-configuration test",
                        "Drain surviving processes", "farm-builds.service")
                assert gamma.succeed(ranges) == original
                status, output = spawned(gamma, "held")
                assert status == 0 and has(gamma, output.strip().splitlines()[-1]), output

            with subtest("a node that joins is found without changing the balancer"):
                gamma.succeed("systemctl start node.service")
                gamma.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/node", timeout=120)
                builders(2)
                assert leader() == beta
                original = worker_name(beta)
                assert worker_name(gamma) != original

            with subtest("a direct build counts once it is published, and the other node substitutes it"):
                out = build(delta, dev, "--argstr name direct --argstr salt farm")
                published(out)
                builder, other = (beta, gamma) if has(beta, out) else (gamma, beta)
                assert has(builder, out) and not has(other, out)
                # Its nix-daemon reads the cache with the nodes' password.
                store = q(BUILDS) if other == gamma else "daemon"
                other.succeed(f"NIX_REMOTE={store} nix-store --realise {out}")
                assert has(other, out)
                # The cache's reads need the nodes' password.
                alpha.succeed("curl --silent --output /dev/null --write-out '%{http_code}' ${cacheUrl}/nix-cache-info | grep -q 401")

            with subtest("the log of a failed build is kept in the cache"):
                failing = "--argstr name noisy --arg fail true"
                refused(delta, nix("build", "--store", q(dev), "--eval-store", "auto", "--impure", "-f", DERIVATIONS, failing, "--no-link"))
                drv = delta.succeed(nix("eval", "--raw", "--impure", "-f", DERIVATIONS, failing, "drvPath")).strip()
                alpha.wait_until_succeeds(f"curl --silent --fail http://127.0.0.1:5751/log/$(basename {drv}) | grep -q 'failing on purpose'", timeout=60)

            with subtest("the build hook: builds where the scheduler says"):
                addresses = {mesh_address(m): m for m in nodes}
                # Two builds, of which the second needs the first.
                expression = "--argstr name joined --arg input '{name = \"inner\"; salt = \"hook\";}'"
                out = delta.succeed(nix("build", "--max-jobs", "0", "--impure", "-f", DERIVATIONS, expression, "--no-link", "--print-out-paths")).strip()
                delta.succeed(f"grep -q hook {out}")
                joined = delta.succeed(nix("eval", "--raw", "--impure", "-f", DERIVATIONS, expression, "drvPath")).strip()
                inner = [d for d in delta.succeed(f"nix-store --query --references {joined}").split() if d.endswith("-inner.drv")]
                assert len(inner) == 1, inner
                # Each ran on the builder that the scheduler gave it to.
                for drv in [os.path.basename(inner[0]), os.path.basename(joined)]:
                    line = beta.succeed(f"journalctl -u node | grep 'event=assigned.*{drv}' | tail -1 || true").strip()
                    address_match = re.search(r"addr=\[([0-9a-f:]+)\]", line)
                    assert address_match is not None, (drv, line)
                    addresses[address_match.group(1)].succeed(f"journalctl -u node | grep -q 'method=BuildDerivation.*drv={drv}'")

            with subtest("the build hook needs only write while the machine builds nothing itself"):
                # The developer's token, which has write, in the machine's place.
                writer = re.sub(r"token-file=[^&\s]*", "token-file=/root/tokens/dev-1", delta.succeed("cat /etc/nix/machines").strip())
                def hooked(expression, jobs="0", machines_line=writer):
                    return nix("build", "--max-jobs", jobs, "--builders", q(machines_line), "--impure", "-f", DERIVATIONS, expression, "--no-link", "--print-out-paths")
                out = delta.succeed(hooked("--argstr name joined --arg input '{name = \"inner\"; salt = \"write\";}'")).strip()
                delta.succeed(f"grep -q write {out}")
                # What the machine built itself has no signature.
                delta.succeed(hooked("--argstr name inner --argstr salt own", jobs="1", machines_line=""))
                refused(delta, hooked("--argstr name joined --arg input '{name = \"inner\"; salt = \"own\";}'"), "lacks a signature by a trusted key")

            with subtest("clients reach neither the builders' list nor WorkerSession"):
                # Envoy answers a gRPC call it refuses with 404 as UNIMPLEMENTED,
                # which both methods are not upstream.
                token = delta.succeed("cat /root/tokens/dev-1").strip()
                def call(path, *headers):
                    options = " ".join(f"-H {q(header)}" for header in headers)
                    return delta.succeed(f"curl --silent --http2 -X POST -H 'content-type: application/grpc' -H 'te: trailers' {options} --output /dev/null --dump-header - https://{FARM}{path}")
                for path in ["/nix.remote.Scheduler/WorkerSession", "/envoy.service.endpoint.v3.EndpointDiscoveryService/StreamEndpoints"]:
                    headers = call(path, f"authorization: Bearer {token}")
                    assert re.search(r"(?im)^grpc-status: 12\r?$", headers), (path, headers)
                # The nodes' port is on the mesh only: no connection to it opens.
                delta.fail(f"timeout 3 bash -c 'exec 3<>/dev/tcp/{FARM}/50052'")

            with subtest("a client's call goes on only with one bearer token, which the nodes judge"):
                # A node takes a call without a token for one of the farm's own.
                basic = "authorization: Basic Zm9vOmJhcg=="
                bearer = f"authorization: Bearer {token}"
                for headers in [[], [basic], ["authorization: Bearer"], [basic, bearer], [bearer, basic], [bearer, bearer]]:
                    answer = call("/nix.remote.NixRemote/StoreInfo", *headers)
                    assert re.search(r"(?im)^grpc-status: 16\r?$", answer), (headers, answer)
                refused(delta, nix("store", "info", "--store", q(grpc(FARM))), "bearer token")
                stranger = issue("stranger")
                refused(delta, nix("store", "info", "--store", q(grpc(FARM, token=stranger))), "no access rule matches 'oidc:farm:stranger'")
                assert json.loads(delta.succeed(nix("store", "info", "--json", "--store", q(dev))))["trusted"] == 0

            with subtest("a mesh service uses the farm without a credential"):
                delta.succeed("systemctl start ci.service")
                delta.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/ci", timeout=120)
                mesh = q(grpc("${gatewayId}.mesh:50061", extra={"insecure": "true", "restart-grace": "30"}))
                delta.wait_until_succeeds(as_ci("store", "info", "--store", mesh), timeout=120)
                # As the farm's nodes take each other.
                assert json.loads(delta.succeed(as_ci("store", "info", "--json", "--store", mesh)))["trusted"] == 1
                published(delta.succeed(as_ci("build", "--store", mesh, "--eval-store", "auto", "--impure", "-f", DERIVATIONS, "--argstr name from-the-mesh", "--no-link", "--print-out-paths")).strip())

            with subtest("the other node takes over when the scheduler stops"):
                old_address = mesh_address(beta)
                beta.succeed("systemctl stop node.service")
                gamma.wait_until_succeeds("nix-grpc-store-ops status node | jq -e '.[0].scheduler == \"serving\"'", timeout=90)
                gamma.succeed("journalctl -u node | grep -q scheduler_take_over")
                out = build(delta, dev, "--argstr name after-failover --argstr salt farm")
                assert has(gamma, out)
                published(out)
                # Stopping the worker leaves its mesh registration alive.
                # Release it before changing the saved address identity.
                beta.succeed("systemctl stop idr-mesh-netns@node.service")
                beta.wait_until_fails("test -e /run/idr-mesh-agent/registered/node", timeout=30)
                beta.succeed("test -s ${nodes.beta.system.services.node.idr.oidc-tokens.niks3.files.token.path}",
                             "rm /var/lib/idr-mesh-agent/node/instance-id", "systemctl start node.service")
                beta.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/node", timeout=120)
                builders(2)
                assert worker_name(beta) == original
                assert mesh_address(beta) != old_address

            with subtest("a builder that is lost hands its build to another"):
                owner = background("lost", 15)
                other = gamma if owner == beta else beta
                # Gone for good, before systemd would start it again.
                owner.succeed("systemctl kill --signal=KILL node.service")
                owner.succeed("systemctl stop node.service")
                out = finished("lost")
                published(out)
                assert has(other, out)
                owner.succeed("systemctl start node.service")
                owner.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/node", timeout=120)
                builders(2)

            with subtest("a build whose outputs the cache does not take fails"):
                # niks3 answers, keeps the scheduler's lock and serves reads, but
                # the storage refuses its uploads.
                garage = "${lib.getExe pkgs.garage_2} bucket {} --write farm --key farm"
                alpha.succeed(garage.format("deny"))
                # The client takes Unavailable for a restart, and waits for its grace.
                hasty = grpc(FARM, token="/root/tokens/dev-1", extra={"reschedule-retries": "0", "restart-grace": "5"})
                refused(delta, nix("build", "--store", q(hasty), "--eval-store", "auto", "--impure", "-f", DERIVATIONS,
                    "--argstr name unpublished --argstr salt outage", "--no-link"), "publish failed")
                alpha.succeed(garage.format("allow"))
                published(build(delta, dev, "--argstr name republished --argstr salt outage"))

            with subtest("the machine renewed its token before each expired"):
                # Each lasts less than a minute, and the test far longer.
                assert delta.succeed(f"cat {MACHINE}") != first
                delta.succeed(nix("store", "info", "--store", q(grpc(FARM, token=MACHINE))))

            with subtest("a deployment that changes nix.conf drains the node, whose replacement offers the new max-jobs"):
                previous = "journalctl -u node --invocation=" + gamma.succeed("systemctl show node -P InvocationID").strip()
                assert background("drained", 30, "--arg features '[\"gamma\"]'") == gamma
                gamma.succeed("/run/booted-system/specialisation/grown/bin/switch-to-configuration test")
                gamma.wait_until_succeeds(f"{previous} | grep -q event=drain_started", timeout=60)
                gamma.succeed("pgrep -f '[e]cho drained '")
                gamma.wait_until_succeeds(f"{previous} | grep -q 'event=drain_done outcome=drained'", timeout=60)
                out = finished("drained")
                published(out)
                # Built by the drained node, not again by its replacement.
                assert re.search(r"method=BuildDerivation .*-drained\.drv .*outputs=1 ", gamma.succeed(previous))
                # beta schedules by now.
                beta.wait_until_succeeds("journalctl -u node | grep -q 'event=worker_hello.* max_jobs=3 '", timeout=60)
                # A node says hello also while it takes no builds.
                gamma.wait_until_succeeds("nix-grpc-store-ops status node | jq -e '.[0].unavailable == []'", timeout=60)
          '';
      });
    };
}
