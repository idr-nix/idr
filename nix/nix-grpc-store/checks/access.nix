# Who may do what with a store: certificates, their access rules in order,
# tokens of an OpenID provider by their claims and audiences, which of a
# certificate and a token counts, rotation of tokens, keys and certificates,
# and the plugin with the Nix it was built for and another. alpha serves the
# store, published on its address, and a second one behind an Envoy ingress;
# beta is the client and the provider.
top: {lib, ...}: {
  # The machines, and what they build, are Linux's.
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      checks.nix-grpc-store-access = pkgs.testers.runNixOSTest ({
        grpcFixture,
        meshFixture,
        ...
      }: let
        inherit (grpcFixture) pki file issuer;
        ingressId = "666666666666";
        egressId = "777777777777";
        # The provider's keys, through the egress on alpha, which its name
        # leads to.
        egress = {
          idr.envoy.gateways.outbound = {
            id = egressId;
            psk = {exec = "printf %s ${meshFixture.psk}";};
          };
          idr.nix-grpc-store.egress = "outbound";
        };
        accessRules = {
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
          mirrors = {
            priority = 30;
            cn = "mirror-*";
            role = "read-only";
          };
          # Sorts first by name, but mirror-* must take precedence.
          exception = {
            priority = 40;
            cn = "mirror-special";
            role = "trusted";
          };
        };
        # A token whose issuer a provider takes, as Kubernetes' service
        # account tokens are: the daemon reads only its claims.
        clusterToken = pkgs.runCommand "cluster-token" {} ''
          part() { printf %s "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }
          printf '%s.%s.%s' "$(part '{"alg":"RS256","typ":"JWT"}')" "$(part '{"iss":"${issuer}","sub":"system:serviceaccount:ci:store"}')" "$(part signature)" > $out
        '';
      in {
        imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
        name = "nix-grpc-store-access";

        nodes.alpha = {config, ...}: {
          virtualisation.memorySize = lib.mkOverride 55 2048;
          # A store that only its ingress reaches, without TLS: callers are
          # told by their tokens.
          system.services.behind = {
            imports = [top.self.modules.service.nix-grpc-store egress];
            idr.mesh.id = "555555555555";
            idr.envoy.gateways.public = {
              id = ingressId;
              psk = {exec = "printf %s ${meshFixture.psk}";};
            };
            idr.nix-grpc-store = {
              ingress = {
                gateways = ["public"];
                domains = ["farm.test"];
              };
              oidc.providers.humans = {
                inherit issuer;
                audience = "store-humans";
                rules = [
                  {
                    bound_claims = {
                      groups = ["dev*"];
                      amr = ["mfa"];
                    };
                    scopes = ["write"];
                  }
                ];
              };
              maxJobs = 1;
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
          # The ingress role: an HTTPS listener with the site's certificate,
          # whose routes the store gives.
          system.services.ingress = grpcFixture.ingress ingressId [config.system.services.behind.idr.envoy.gateways.public.module];
          # The egress role, for both stores.
          system.services.egress = {
            imports = [
              top.self.modules.service.envoy
              config.system.services.behind.idr.envoy.gateways.outbound.module
              config.system.services.store.idr.envoy.gateways.outbound.module
            ];
            idr.mesh.id = egressId;
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes grpcFixture.issuerRoutes;
          };
          system.services.store = {
            imports = [top.self.modules.service.nix-grpc-store egress];
            idr.network.links.physical.publish.grpc = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 50051;
            };
            idr.mesh = {
              id = "111111111111";
            };
            idr.nix-grpc-store = {
              tls = {
                certFile = file "store.pem";
                keyFile = file "store.key";
                clientCaFile = "${pki}/client-ca.pem";
              };
              inherit accessRules;
              oidc.providers = {
                humans = {
                  inherit issuer;
                  audience = "store-humans";
                  rules = [
                    {
                      bound_claims = {
                        groups = ["dev*"];
                        amr = ["mfa"];
                      };
                      scopes = ["write"];
                    }
                    {
                      bound_subject = ["admin-*"];
                      bound_claims.groups = ["ops"];
                      scopes = ["admin"];
                    }
                    {
                      bound_claims."org.team" = ["readers"];
                      scopes = ["read"];
                    }
                  ];
                };
                ci = {
                  inherit issuer;
                  audience = "store-ci";
                  rules = [
                    {
                      bound_claims = {
                        repository = ["example/*"];
                        ref = ["refs/heads/main"];
                      };
                      scopes = ["admin"];
                    }
                    {
                      bound_claims.repository = ["example/*"];
                      scopes = ["read"];
                    }
                  ];
                };
                agents = {
                  inherit issuer;
                  audience = "store-agents";
                  rules = [
                    {
                      bound_claims.client_id = ["agent-*"];
                      scopes = ["read"];
                    }
                    {
                      bound_claims = {
                        client_id = ["agent-*"];
                        builds = ["allowed"];
                      };
                      scopes = ["write"];
                    }
                  ];
                };
                closed = {
                  inherit issuer;
                  audience = "store-closed";
                  rules = [];
                };
                legacy = {
                  inherit issuer;
                  audience = "store-legacy";
                  bound_claims.groups = ["legacy"];
                };
                # As niks3 reads it too, whose pins restrict nothing here; its
                # issuer comes from its bearer token, a runtime secret.
                cluster = {
                  audience = "store-cluster";
                  bearer_token_file = {
                    exec = "cat ${clusterToken}";
                    secrets = {};
                  };
                  rules = [
                    {
                      bound_claims.groups = ["cluster"];
                      scopes = ["write"];
                      pins = ["release-*"];
                    }
                  ];
                };
              };
              metricsListen = "[::]:9464";
              # Two builders behind the machine's nix-daemon.
              maxJobs = 2;
            };
          };
          # A deployment that takes write access from dev-*.
          specialisation.restricted.configuration.system.services.store.idr.nix-grpc-store.accessRules.dev.enable = false;
        };

        nodes.beta = {
          imports = [grpcFixture.idp];
          idr.nix-grpc-store.client = {
            enable = true;
            # A second Nix, for which the plugin has a build of its own.
            nixPackages = [pkgs.nix pkgs.nixVersions.nix_2_34];
            profiles = {
              ci = {
                address = "store.test:50051";
                parameters = {
                  client-cert = file "ci.pem";
                  client-key = file "ci.key";
                };
              };
              human = {
                address = "store.test:50051";
                parameters = {
                  client-cert = file "stranger.pem";
                  client-key = file "stranger.key";
                };
                login = {
                  inherit issuer;
                  clientId = "nix-cli";
                  audience = "store-humans";
                  flow = "device";
                };
              };
            };
          };
          # nix_2_36 loads the same plugin files and finds no build for itself.
          system.extraDependencies = [pkgs.nixVersions.nix_2_34 pkgs.nixVersions.nix_2_36];
        };

        testScript =
          grpcFixture.script
          + ''
            STORE = "store.test:50051"
            TOKENS = "/root/tokens"

            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.succeed("systemctl start store.service")
            alpha.wait_for_unit("store.service")
            alpha.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/store", timeout=120)
            beta.wait_for_unit("test-idp.service")
            beta.succeed(f"mkdir -p {TOKENS}")
            beta.wait_until_succeeds(nix("store", "info", "--store", shlex.quote(grpc(STORE, "ci"))), timeout=60)

            # A path that only beta has, signed or not, to copy.
            def local_path(salt):
                return build(beta, "auto", f"--argstr name local --argstr salt {salt}", eval_store="auto")

            def sign(path):
                beta.succeed(f"printf %s {shlex.quote('${grpcFixture.signing.secret}')} > /root/signing.key")
                beta.succeed(nix("store", "sign", "-k", "/root/signing.key", path))

            def trusted(store):
                return json.loads(beta.succeed(nix("store", "info", "--json", "--store", shlex.quote(store))))["trusted"]

            def can_write(store, salt):
                path = local_path(salt)
                sign(path)
                status, output = beta.execute(nix("copy", "--to", shlex.quote(store), path) + " 2>&1")
                return status == 0

            with subtest("the plugin of each Nix, and none for another"):
                out = accepted(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "ci"))))
                assert "Trusted: 1" in out, out
                # The loader picks the build of the Nix that loads it.
                out = accepted(beta, "${pkgs.nixVersions.nix_2_34}/bin/nix --extra-experimental-features nix-command store info --store " + shlex.quote(grpc(STORE, "ci")))
                assert "Trusted: 1" in out, out
                # A Nix without a build says so, leaves the scheme out, and ends as
                # any failure does, without a crash.
                status, out = beta.execute("${pkgs.nixVersions.nix_2_36}/bin/nix --extra-experimental-features nix-command store info --store " + shlex.quote(grpc(STORE, "ci")) + " 2>&1")
                assert status == 1, (status, out)
                assert "grpc:// stores are unavailable" in out, out
                report = json.loads(beta.succeed("nix-grpc-store doctor ci"))
                assert report["server"]["reached"] and report["server"]["trusted"], report
                assert "ci-runner" in report["certificate"]["subject"], report

            with subtest("certificates have the role of the first rule that matches"):
                assert trusted(grpc(STORE, "ci")) == 1
                beta.succeed("echo raw > /root/raw && " + nix("store", "add-file", "--store", shlex.quote(grpc(STORE, "ci")), "/root/raw"))
                dev = grpc(STORE, "dev")
                assert trusted(dev) == 0
                # Content of its own: a path that the store has already needs no call.
                beta.succeed("echo raw-dev > /root/raw-dev")
                refused(beta, nix("store", "add-file", "--store", shlex.quote(dev), "/root/raw-dev"), "may not call Connect")
                unsigned = local_path("unsigned")
                refused(beta, nix("copy", "--to", shlex.quote(dev), unsigned), "signature")
                assert can_write(dev, "dev")
                # Repair rewrites paths: trusted only.
                refused(beta, nix("build", "--store", shlex.quote(dev), "--eval-store", "auto", "--impure", "-f", DERIVATIONS, "--argstr name repaired", "--repair", "--no-link"))
                alpha.succeed("journalctl -u store | grep -q 'event=denied method=BuildDerivation(repair) cn=dev-alice'")
                mirror = grpc(STORE, "mirror")
                served = build(alpha, "auto", "--argstr name served")
                beta.succeed(nix("path-info", "--store", shlex.quote(mirror), served))
                assert not can_write(mirror, "mirror")
                # A later, narrower rule is never reached.
                assert not can_write(grpc(STORE, "special"), "special")
                alpha.succeed("journalctl -u store | grep -q 'event=denied method=AddMultipleToStore cn=mirror-special role=read-only'")
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "stranger"))), "no access rule matches 'stranger'")
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "rogue"))))
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "expired"))), "expired")
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE))), "requires a TLS client certificate or bearer token")

            with subtest("tokens have the highest role of the rules that they meet"):
                def token(name, **claims):
                    return mint(beta, f"{TOKENS}/{name}", **claims)
                def with_token(name, **claims):
                    return grpc(STORE, token=token(name, **claims))
                human = with_token("human", aud="store-humans", sub="alice", groups=["dev-team"], amr=["pwd", "mfa"])
                assert trusted(human) == 0 and can_write(human, "human")
                # Without a second factor, no rule of the provider is met.
                refused(beta, nix("store", "info", "--store", shlex.quote(with_token("weak", aud="store-humans", sub="alice", groups=["dev-team"], amr=["pwd"]))), "no access rule matches 'oidc:humans:alice'")
                assert trusted(with_token("admin", aud="store-humans", sub="admin-1", groups=["ops"])) == 1
                reader = with_token("reader", aud="store-humans", sub="carol", org={"team": "readers"})
                assert trusted(reader) == 0 and not can_write(reader, "reader")
                assert trusted(with_token("main", aud="store-ci", sub="repo:example/app", repository="example/app", ref="refs/heads/main")) == 1
                branch = with_token("branch", aud="store-ci", sub="repo:example/app", repository="example/app", ref="refs/heads/feature")
                assert trusted(branch) == 0 and not can_write(branch, "branch")
                # A token for several audiences has the highest role of their providers.
                assert trusted(with_token("both", aud=["store-agents", "store-ci"], sub="x", client_id="agent-1", repository="example/app", ref="refs/heads/main")) == 1
                agent = with_token("agent", aud="store-agents", sub="agent-1", client_id="agent-1")
                assert not can_write(agent, "agent")
                assert can_write(with_token("builder", aud="store-agents", sub="agent-1", client_id="agent-1", builds="allowed"), "builder")
                refused(beta, nix("store", "info", "--store", shlex.quote(with_token("closed", aud="store-closed", sub="x"))), "no access rule matches")
                assert can_write(with_token("legacy", aud="store-legacy", sub="x", groups=["legacy"]), "legacy")
                assert can_write(with_token("cluster", aud="store-cluster", sub="x", groups=["cluster"]), "cluster")
                refused(beta, nix("store", "info", "--store", shlex.quote(with_token("other", aud="elsewhere", sub="x", groups=["developers"]))), "bearer token rejected")
                now = int(alpha.succeed("date +%s"))
                refused(beta, nix("store", "info", "--store", shlex.quote(with_token("late", aud="store-legacy", sub="x", groups=["legacy"], exp=now - 120))), "bearer token rejected")
                # Within the minute of leeway.
                accepted(beta, nix("store", "info", "--store", shlex.quote(with_token("leeway", aud="store-legacy", sub="x", groups=["legacy"], exp=now - 30))))

            with subtest("a certificate that a rule matches counts before a token"):
                write = token("write", aud="store-legacy", sub="x", groups=["legacy"])
                assert not can_write(grpc(STORE, "mirror", token=write), "cert-first")
                assert can_write(grpc(STORE, "stranger", token=write), "token-next")
                # Without token-file, Nix also presents a certificate that it finds,
                # which then decides; with it, none.
                beta.succeed("mkdir -p /root/.local/share/nix-grpc-store && cp /run/test-pki/mirror.pem /root/.local/share/nix-grpc-store/client.crt && cp /run/test-pki/mirror.key /root/.local/share/nix-grpc-store/client.key")
                path = local_path("ambient")
                sign(path)
                refused(beta, f"NIX_GRPC_TOKEN_FILE={write} " + nix("copy", "--to", shlex.quote(grpc(STORE)), path), "read-only")
                beta.succeed(nix("copy", "--to", shlex.quote(grpc(STORE, token=write)), path))
                beta.succeed("rm -r /root/.local/share/nix-grpc-store")

            with subtest("rotation"):
                # A token file is read again for each call.
                rotating = token("rotating", aud="store-humans", sub="carol", org={"team": "readers"})
                assert not can_write(grpc(STORE, token=rotating), "before")
                token("rotating", aud="store-humans", sub="alice", groups=["developers"], amr=["mfa"])
                assert can_write(grpc(STORE, token=rotating), "after")
                # A renewed server certificate in place, without a restart.
                pid = alpha.succeed("systemctl show store -P MainPID").strip()
                settings = json.loads(alpha.succeed("cat /etc/system-services/store/nix-grpc-store.json"))["arguments"]
                cert = settings[settings.index("--tls-cert") + 1]
                key = settings[settings.index("--tls-key") + 1]
                # s_client may report EOF after returning the peer's certificate.
                serial = f"(timeout 5 openssl s_client -connect {STORE} -servername store.test -alpn h2 < /dev/null 2>/dev/null || true) | openssl x509 -noout -serial"
                before = beta.succeed(serial).strip()
                renewed = beta.succeed(f"openssl x509 -in {PKI}/store-renewed.pem -noout -serial").strip()
                assert before != renewed, before
                alpha.succeed(f"cp {PKI}/store-renewed.key {key}.new && mv {key}.new {key} && cp {PKI}/store-renewed.pem {cert}.new && mv {cert}.new {cert}")
                beta.wait_until_succeeds(f"test \"$({serial})\" = {shlex.quote(renewed)}", timeout=60)
                assert alpha.succeed("systemctl show store -P MainPID").strip() == pid
                accepted(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "ci"))))
                # A new signing key of the provider: the daemon reads its keys again.
                beta.succeed(f"curl --silent --fail --cacert {PKI}/server-ca.pem -X POST {ISSUER}/rotate")
                rotated = with_token("rotated", aud="store-legacy", sub="x", groups=["legacy"])
                beta.wait_until_succeeds(nix("store", "info", "--store", shlex.quote(rotated)), timeout=60)

            with subtest("a stream that has begun outlives its token"):
                now = int(alpha.succeed("date +%s"))
                short = token("short", aud="store-legacy", sub="x", groups=["legacy"], exp=now - 50)
                out = build(beta, grpc(STORE, token=short), "--argstr name outlived --arg sleep 20")
                assert alpha.succeed(f"cat {out}").startswith("outlived"), out
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, token=short))), "bearer token rejected")

            with subtest("a user's token works alongside a client certificate without a matched role"):
                state = "/root/oidc [state]"
                cli = f"XDG_STATE_HOME={shlex.quote(state)} nix-grpc-store"
                beta.succeed(f"{cli} login human")
                assert beta.succeed(f"stat -c %a {shlex.quote(state + '/nix-grpc-store/human.token')}").strip() == "600"
                beta.succeed(f"{cli} nix human store info")
                report = json.loads(beta.succeed(f"{cli} doctor human"))
                assert report["certificate"]["subject"] == "CN=stranger" and report["token"]["source"] == "uri", report
                # The browser's flow, whose redirect this machine follows.
                # As a service of its own: a background process of the test shell ends with it.
                beta.succeed("systemd-run --unit=login-browser --property=StandardOutput=file:/root/login.json --property=StandardError=file:/root/login.log ${lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-oidc-login} --issuer ${issuer} --client-id nix-cli --parameter audience=store-humans --no-browser --json")
                beta.wait_until_succeeds("grep -q https:// /root/login.log", timeout=60)
                beta.succeed("curl --silent --location --cacert ${pki}/server-ca.pem \"$(grep -o 'https://[^ ]*' /root/login.log)\"")
                beta.wait_until_fails("systemctl is-active --quiet login-browser", timeout=60)
                browser = json.loads(beta.succeed("cat /root/login.json"))["access_token"]
                beta.succeed(f"printf %s {shlex.quote(browser)} > {TOKENS}/browser")
                assert can_write(grpc(STORE, token=f"{TOKENS}/browser"), "browser")

            with subtest("no secret in arguments, journal or settings"):
                pid = alpha.succeed("systemctl show store -P MainPID").strip()
                for key in ["store", "store-renewed"]:
                    secret = alpha.succeed(f"sed -n 2p {PKI}/{key}.key").strip()
                    alpha.fail(f"grep -qF -- {shlex.quote(secret)} /proc/{pid}/cmdline /etc/system-services/store/nix-grpc-store.json")
                    alpha.fail(f"journalctl -b | grep -qF -- {shlex.quote(secret)}")
                # The OIDC configuration has the bearer token's path, and the
                # fields of niks3's as they were given.
                settings = json.loads(alpha.succeed("cat /etc/system-services/store/nix-grpc-store.json"))["arguments"]
                oidc = json.loads(alpha.succeed(f"cat {settings[settings.index('--oidc-config') + 1]}"))
                bearer = oidc["providers"]["cluster"]["bearer_token_file"]
                assert bearer.startswith("/run/") and alpha.succeed(f"cat {bearer}") == alpha.succeed("cat ${clusterToken}"), oidc
                assert oidc["providers"]["cluster"]["rules"][0]["pins"] == ["release-*"], oidc
                jwt = beta.succeed(f"cut -c1-40 {TOKENS}/write").strip()
                alpha.fail(f"journalctl -b | grep -qF -- {shlex.quote(jwt)}")

            with subtest("a store behind an ingress tells its callers by their tokens"):
                alpha.succeed("systemctl start behind.service ingress.service")
                alpha.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/behind", timeout=120)
                # Without a port, the client connects to 443, where the ingress listens.
                def behind(name, **claims):
                    return grpc("farm.test", token=token(name, **claims))
                writer = behind("ingress", aud="store-humans", sub="alice", groups=["dev-team"], amr=["mfa"])
                beta.wait_until_succeeds(nix("store", "info", "--store", shlex.quote(writer)), timeout=120)
                assert trusted(writer) == 0 and can_write(writer, "ingress")
                # Its uploads have windows of their own, on a chain of its own.
                own = "jq -e '[.. | objects | select(.name? == \"555555555555-https\")][0] | [.. | objects | select(.initial_stream_window_size? == 1048576)] | length == 1'"
                alpha.succeed(f"curl --silent --unix-socket /run/idr-envoy-ingress/admin http://envoy/config_dump | {own}")
                # A build that outlasts Envoy's ordinary time for a response.
                out = build(beta, writer, "--argstr name behind --arg sleep 20")
                assert alpha.succeed(f"cat {out}").startswith("behind"), out
                refused(beta, nix("store", "info", "--store", shlex.quote(behind("ingress-weak", aud="store-humans", sub="alice", groups=["dev-team"], amr=["pwd"]))), "no access rule matches 'oidc:humans:alice'")
                # The ingress passes no certificate on: such a caller is unknown.
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc("farm.test", "ci"))), "requires a TLS client certificate or bearer token")

            with subtest("a deployment that takes a rule restarts the daemon with the new policy"):
                pid = alpha.succeed("systemctl show store -P MainPID").strip()
                alpha.succeed("/run/booted-system/specialisation/restricted/bin/switch-to-configuration test")
                alpha.wait_until_succeeds(f"test \"$(systemctl show store -P MainPID)\" != {pid} && systemctl is-active store", timeout=120)
                beta.wait_until_succeeds(nix("store", "info", "--store", shlex.quote(grpc(STORE, "ci"))), timeout=60)
                refused(beta, nix("store", "info", "--store", shlex.quote(grpc(STORE, "dev"))), "no access rule matches 'dev-alice'")
          '';
      });
    };
}
