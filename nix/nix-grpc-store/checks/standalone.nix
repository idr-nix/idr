# A store and builder on its own, as a developer and CI use it: direct
# builds whose outputs stay on the builder until fetched, the build hook with
# locally built inputs, substitution that only writers can cause, build logs,
# a nix-daemon with a store of its own, on a file system of its own whose
# lack of room stops its builders, that two further workloads share, and one
# of the operator's for a fourth, garbage collection with and without durable
# roots, a recovery set restored elsewhere, draining, capacity withdrawn
# while the nix-daemon is away, clients' profiles of upstream's parameters,
# on a machine and in a development shell, and a service on the mesh that
# uses a store without a credential. alpha serves; beta is the client.
top: {lib, ...}: {
  # The machines, and what they build, are Linux's.
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      checks.nix-grpc-store-standalone = pkgs.testers.runNixOSTest ({
        grpcFixture,
        meshFixture,
        nodes,
        ...
      }: let
        sharedId = "777777777777";
        ciId = "888888888888";
        buildsId = "444444444444";
        inherit (grpcFixture) pki file;
        externalSocket = "/run/custom-nix/zoë~?%2F.sock";
        credentialDir = "/run/zoë-中🦥 [dev]%2F?&=+#";
        encodedProfile = {
          address = "store.test:50051";
          parameters = {
            client-cert = "${credentialDir}/dev.pem";
            client-key = "${credentialDir}/dev.key";
            restart-grace = 0;
          };
        };
        tls = {
          certFile = file "store.pem";
          keyFile = file "store.key";
          clientCaFile = "${pki}/client-ca.pem";
        };
        publish = port: {
          grpc = {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            inherit port;
          };
        };
        inherit (top.self.packages.${system}) nix-grpc nix-grpc-tools;
        # The command as a development shell has it, with a profile of its own.
        shellCommand = top.self.packages.${system}.nix-grpc-store-cli.withProfiles {
          dev = encodedProfile;
        };
      in {
        imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
        name = "nix-grpc-store-standalone";

        nodes.alpha = {config, ...}: {
          imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
          system.services = {
            store = {
              imports = [top.self.modules.service.nix-grpc-store];
              idr.network.links.physical.publish = publish 50051;
              idr.mesh = {
                id = "111111111111";
              };
              idr.nix-grpc-store = {
                inherit tls;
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
                };
                metricsListen = "127.0.0.1:9464";
                workerName = "local-builder";
              };
            };
            # Behind the operator's nix-daemon, which offers a feature of its
            # own.
            external = {
              imports = [top.self.modules.service.nix-grpc-store];
              idr.network.links.physical.publish = publish 50053;
              idr.mesh = {
                id = "333333333333";
              };
              idr.nix-grpc-store = {
                inherit tls;
                listen = "[::]:50053";
                proxySocket = externalSocket;
                backend = {
                  units = ["custom-nix-daemon.socket"];
                  nixConfDir = "/etc/custom-nix";
                };
                accessRules = {
                  ci = {
                    priority = 10;
                    cn = "ci-*";
                    role = "trusted";
                  };
                };
              };
            };
            # A store for the mesh's own services, which need no credential:
            # the mesh admits them by the key that each shares with the store.
            shared = {
              imports = [top.self.modules.service.nix-grpc-store];
              idr.mesh = {
                id = sharedId;
                peers.${ciId} = {
                  psk = {exec = "printf %s ${meshFixture.psk}";};
                  inbound.grpc = {
                    proto = "tcp";
                    port = 50051;
                  };
                };
              };
              idr.nix-grpc-store = {
                networkTrust = true;
                trustClients = true;
                backend.daemon = "ci-builds";
                maxJobs = 1;
                # The daemon's root is a small file system here.
                minFree = "0";
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            # Another workload behind that nix-daemon, which offers a feature
            # that the machine's does not.
            isolated = {
              imports = [top.self.modules.service.nix-grpc-store];
              idr.network.links.physical.publish = publish 50052;
              idr.mesh = {
                id = "222222222222";
              };
              idr.nix-grpc-store = {
                inherit tls;
                listen = "[::]:50052";
                backend.daemon = "ci-builds";
                maxJobs = 1;
                accessRules = {
                  ci = {
                    priority = 10;
                    cn = "ci-*";
                    role = "trusted";
                  };
                };
                stopTimeout = 5;
                # Less than the daemon's root has, and than /nix has.
                minFree = "64M";
                metricsListen = "127.0.0.1:9465";
              };
            };
            # A nix-daemon with a store of its own.
            ci-builds = {
              imports = [top.self.modules.service.nix-daemon];
              idr.mesh.id = buildsId;
              idr.nix-daemon.root = "/srv/ci-builds";
              idr.nix-daemon.settings = {
                system-features = ["isolated"];
                max-jobs = 2;
              };
            };
          };
          # A nix-daemon of the operator's, which admits the workload's user.
          systemd.sockets.custom-nix-daemon = {
            wantedBy = ["sockets.target"];
            listenStreams = [(lib.replaceStrings ["%"] ["%%"] externalSocket)];
            socketConfig = {
              SocketMode = "0666";
              FileDescriptorName = "nix-daemon.socket";
            };
          };
          systemd.services.custom-nix-daemon = {
            requires = ["custom-nix-daemon.socket"];
            environment.NIX_CONF_DIR = "/etc/custom-nix";
            serviceConfig = {
              ExecStart = "${lib.getExe' config.nix.package "nix-daemon"} --daemon";
              KillMode = "process";
            };
          };
          environment.etc."custom-nix/nix.conf".text = let
            inherit (config.system.services.external.idr.nix-grpc-store) user;
          in ''
            include /etc/nix/nix.conf
            allowed-users = root ${user}
            trusted-users = root ${user}
            system-features = external
          '';
          # A cache that the machine's nix-daemon substitutes from.
          nix.settings.substituters = lib.mkForce ["file:///var/cache/test-cache"];
          systemd.tmpfiles.rules = ["d /var/cache/test-cache 0755 root root -"];
          users.users.alice.isNormalUser = true;
          # The root of the nix-daemon with a store of its own is a file
          # system of its own, as a dataset would be.
          virtualisation.fileSystems."/srv/ci-builds" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = ["size=192M" "mode=0755"];
          };
          # A user of the nix-daemon with a store of its own.
          users.users.bob = {
            isNormalUser = true;
            extraGroups = [config.system.services.ci-builds.idr.nix-daemon.group];
          };
        };

        nodes.beta = {
          system.services.ci = grpcFixture.meshClient ciId nodes.alpha.system.services.shared.idr.mesh.peers.${ciId}.module;
          idr.nix-grpc-store.client = {
            enable = true;
            profiles.encoded = encodedProfile;
            profiles.ci = {
              address = "store.test:50051";
              parameters = {
                client-cert = file "ci.pem";
                client-key = file "ci.key";
              };
            };
            # Of upstream's parameters, with runtime secrets, and no wait.
            profiles.quick = {
              address = "store.test:50051";
              parameters = {
                client-cert = file "dev.pem";
                client-key = file "dev.key";
                connect-timeout = 0;
                restart-grace = 0;
                max-connections = 2;
              };
            };
            buildMachines.store = {
              profile = "ci";
              systems = [pkgs.stdenv.hostPlatform.system];
              maxJobs = 4;
            };
          };
        };

        testScript =
          grpcFixture.script
          + ''
            import time

            STORE = "store.test:50051"
            ISOLATED = "store.test:50052"
            EXTERNAL = "store.test:50053"
            # The nix-daemon with a store of its own.
            BUILDS = "${nodes.alpha.system.services.ci-builds.idr.nix-daemon.store}"
            BUILDS_ROOT = "${nodes.alpha.system.services.ci-builds.idr.nix-daemon.root}"
            dev = grpc(STORE, "dev")
            mirror = grpc(STORE, "mirror")
            q = shlex.quote

            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            # The builds' coreutils, which that store lacks.
            alpha.wait_until_succeeds(nix("store", "info", "--store", q(BUILDS)), timeout=120)
            alpha.succeed(nix("copy", "--no-check-sigs", "--to", q(BUILDS), "${nodes.alpha.nixpkgs.pkgs.coreutils}"))
            alpha.succeed("systemctl start store.service isolated.service external.service")
            for unit in ["store", "isolated", "external"]:
                alpha.wait_for_unit(f"{unit}.service")
                alpha.wait_until_succeeds(f"test -e /run/idr-mesh-agent/registered/{unit}", timeout=120)
            beta.wait_until_succeeds(nix("store", "info", "--store", q(grpc(STORE, "ci"))), timeout=60)
            beta.wait_until_succeeds(nix("store", "info", "--store", q(grpc(ISOLATED, "ci"))), timeout=60)
            beta.wait_until_succeeds(nix("store", "info", "--store", q(grpc(EXTERNAL, "ci"))), timeout=60)

            with subtest("the collector scrapes the daemon directly"):
                alpha.wait_for_unit("telemetry-collector.service")
                metrics = "${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.store.metrics.nix-grpc-store.address}"
                worker = q('^nix_grpc_build_info{.*worker="local-builder"')
                alpha.wait_until_succeeds(inside(f"curl --silent --fail http://{metrics}/metrics | grep {worker}", "telemetry-collector"), timeout=30)

            def drv(args):
                return beta.succeed(nix("eval", "--raw", "--impure", "-f", DERIVATIONS, args, "drvPath")).strip()

            with subtest("a direct build leaves its output on the builder until it is fetched"):
                out = build(beta, dev, "--argstr name direct --argstr salt direct")
                alpha.succeed(f"grep -q direct {out}")
                beta.fail(f"test -e {out}")
                beta.succeed(nix("copy", "--no-check-sigs", "--from", q(dev), out))
                beta.succeed(f"grep -q direct {out}")
                alpha.succeed("journalctl -u store | grep -q 'event=rpc method=BuildDerivation cn=dev-alice'")

            with subtest("the build hook sends inputs that this machine built"):
                # Built here, unsigned, and needed by the build there.
                local = build(beta, "auto", "--argstr name hooked-input --argstr salt hook", extra="--builders '''")
                out = beta.succeed(nix("build", "--max-jobs", "0", "--impure", "-f", DERIVATIONS,
                    "--argstr name hooked --arg input '{name = \"hooked-input\"; salt = \"hook\";}'", "--no-link", "--print-out-paths")).strip()
                beta.succeed(f"grep -q hook {out}")
                alpha.succeed(f"test -e {local} && test -e {out}")
                alpha.succeed("journalctl -u store | grep -q 'event=rpc method=BuildDerivation cn=ci-runner'")

            with subtest("only a writer makes the builder substitute"):
                cached = build(alpha, "auto", "--argstr name cached --argstr salt cache")
                alpha.succeed(f"printf %s {q('${grpcFixture.signing.secret}')} > /root/signing.key")
                alpha.succeed(nix("store", "sign", "-k", "/root/signing.key", cached))
                alpha.succeed(nix("copy", "--to", "file:///var/cache/test-cache", cached))
                alpha.succeed(nix("store", "delete", cached))
                same = build(beta, "auto", "--argstr name cached --argstr salt cache", extra="--builders '''")
                assert same == cached, (same, cached)
                refused(beta, nix("copy", "--substitute-on-destination", "--to", q(mirror), cached), "may not call")
                alpha.fail(f"test -e {cached}")
                beta.succeed(nix("copy", "--substitute-on-destination", "--to", q(dev), cached))
                # The builder's copy came from the cache, with its signature, not
                # from beta, whose copy has none.
                info = json.loads(alpha.succeed(nix("path-info", "--json", cached)))
                signatures = info[cached]["signatures"] if isinstance(info, dict) else info[0]["signatures"]
                assert any(s.startswith("nix-grpc-test-1:") for s in signatures), info

            with subtest("a reader reads every build log of the store"):
                failing = "--argstr name noisy --arg fail true"
                refused(beta, nix("build", "--store", q(dev), "--eval-store", "auto", "--impure", "-f", DERIVATIONS, failing, "--no-link"))
                assert "failing on purpose" in beta.succeed(nix("log", "--store", q(mirror), drv(failing)))

            with subtest("a workload behind a nix-daemon with a store of its own"):
                isolated = grpc(ISOLATED, "ci", extra={"restart-grace": "3"})
                out = build(beta, isolated, "--argstr name isolated --arg features '[\"isolated\"]'")
                # In that store alone, built by the daemon's user.
                alpha.succeed(nix("path-info", "--store", q(BUILDS), out))
                alpha.succeed(f"test -e {BUILDS_ROOT}{out}")
                alpha.fail(f"test -e {out}")
                alpha.succeed(f"test \"$(stat -c %U {BUILDS_ROOT}{out})\" = ${nodes.alpha.system.services.ci-builds.idr.nix-daemon.user}")
                alpha.succeed(f"nix-grpc-store-ops pin isolated kept {out}")
                # The pin keeps it from that daemon's garbage collector.
                alpha.succeed(nix("store", "gc", "--store", q(BUILDS)))
                alpha.succeed(f"test -e {BUILDS_ROOT}{out}")
                alpha.succeed("nix-grpc-store-ops unpin isolated kept")
                alpha.succeed(nix("copy", "--no-check-sigs", "--to", q(BUILDS), "${nodes.alpha.nixpkgs.pkgs.coreutils}"))
                refused(beta, nix("build", "--store", q(grpc(STORE, "ci", extra={"restart-grace": "3"})), "--eval-store", "auto", "--impure", "-f", DERIVATIONS,
                    "--argstr name elsewhere --arg features '[\"isolated\"]'", "--no-link"), "isolated")
                # Only root and the daemon's clients reach it.
                alpha.succeed(nix("store", "info", "--store", q(BUILDS)))
                alpha.succeed("su - bob -c " + q(nix("store", "info", "--store", q(BUILDS))))
                alpha.fail("su - alice -c " + q(nix("store", "info", "--store", q(BUILDS))))

            with subtest("its builder takes no builds while the daemon's root lacks room, whatever /nix has"):
                status = "nix-grpc-store-ops status isolated | jq -e "
                alpha.wait_until_succeeds(status + q(".[0].unavailable == []"), timeout=30)
                alpha.succeed(f"test \"$(df --output=avail -B1 /nix/store | tail -1)\" -gt {64 << 20}")
                free = int(alpha.succeed(f"df --output=avail -B1 {BUILDS_ROOT} | tail -1"))
                alpha.succeed(f"fallocate -l {free - (16 << 20)} {BUILDS_ROOT}/filler")
                alpha.wait_until_succeeds(status + q(".[0].unavailable | any(test(\"low_disk\"))"), timeout=30)
                alpha.succeed(f"rm {BUILDS_ROOT}/filler")
                alpha.wait_until_succeeds(status + q(".[0].unavailable == []"), timeout=30)

            with subtest("a workload behind a nix-daemon of the operator's"):
                out = build(beta, grpc(EXTERNAL, "ci", extra={"restart-grace": "3"}), "--argstr name external --arg features '[\"external\"]'")
                alpha.succeed(nix("path-info", out))
                alpha.succeed("journalctl -u custom-nix-daemon | grep -q 'user nix-grpc-external'")
                # idr configures none of its nix-daemons for it.
                alpha.fail("grep -q nix-grpc-external /etc/nix/nix.conf ${nodes.alpha.system.services.ci-builds.idr.nix-daemon.nixConfDir}/nix.conf")
                alpha.succeed("nix-grpc-store-ops preflight")
                pid = alpha.succeed("systemctl show external -P MainPID").strip()
                environment = alpha.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ").splitlines()
                assert "NIX_REMOTE=unix:///run/custom-nix/zo%C3%AB~%3F%252F.sock" in environment

            with subtest("profiles of upstream's parameters, on the machine and in a development shell"):
                uri = beta.succeed("nix-grpc-store uri quick").strip()
                for part in ["client-cert=/run/", "client-key=/run/", "connect-timeout=0", "restart-grace=0", "max-connections=2"]:
                    assert part in uri, uri
                beta.succeed("nix-grpc-store nix quick store info")
                directory = q("${credentialDir}")
                beta.succeed(f"mkdir -p {directory} && cp /run/test-pki/dev.pem /run/test-pki/dev.key {directory}/")
                beta.succeed("nix-grpc-store nix encoded store info")
                out = accepted(beta, "${shellCommand}/bin/nix-grpc-store nix dev store info")
                assert "Trusted: 0" in out, out
                # A copy stands for another build of the plugin, which a
                # machine of another revision loads: the wrapper's own takes
                # its place.
                beta.succeed("mkdir -p /run/other-nix-plugins /run/other-grpc-plugin && cp -rL ${nodes.beta.idr.nix-grpc-store.client.plugin}/lib /run/other-grpc-plugin/")
                plugin_config = beta.succeed("NIX_CONFIG='plugin-files = /run/other-nix-plugins /run/other-grpc-plugin/lib/nix/plugins' ${nix-grpc}/bin/nix-grpc --extra-experimental-features nix-command config show plugin-files")
                assert "/run/other-nix-plugins" in plugin_config and "nix-grpc-store" in plugin_config and "/run/other-grpc-plugin" not in plugin_config, plugin_config
                beta.succeed(f"${nix-grpc-tools}/bin/nix-eval-jobs --eval-store {q(dev)} --expr '{{}}' --workers 1")

            with subtest("a mesh service uses a store without a credential"):
                alpha.succeed("systemctl start shared.service")
                beta.succeed("systemctl start ci.service")
                beta.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/ci", timeout=120)
                shared = q(grpc("${sharedId}.mesh:50051", extra={"insecure": "true"}))
                beta.wait_until_succeeds(as_ci("store", "info", "--store", shared), timeout=120)
                assert json.loads(beta.succeed(as_ci("store", "info", "--json", "--store", shared)))["trusted"] == 1
                out = beta.succeed(as_ci("build", "--store", shared, "--eval-store", "auto", "--impure", "-f", DERIVATIONS, "--argstr name from-the-mesh", "--no-link", "--print-out-paths")).strip()
                assert alpha.succeed(f"cat {BUILDS_ROOT}{out}").startswith("from-the-mesh"), out

            with subtest("garbage collection keeps durable roots and running builds"):
                copied = build(beta, "auto", "--argstr name copied --argstr salt gc", extra="--builders '''")
                beta.succeed(f"printf %s {q('${grpcFixture.signing.secret}')} > /root/signing.key")
                beta.succeed(nix("store", "sign", "-k", "/root/signing.key", copied))
                beta.succeed(nix("copy", "--to", q(dev), copied))
                alpha.succeed(f"test -e {copied}")
                alpha.succeed("nix-store --gc > /dev/null")
                # A copy leaves no root behind.
                alpha.fail(f"test -e {copied}")
                # Built here: a client's build would stay held by its session
                # for an hour.
                kept = build(alpha, "auto", "--argstr name kept --argstr salt gc")
                alpha.succeed(f"nix-grpc-store-ops pin store kept {kept}")
                spawn(beta, "during", nix('build', '--store', q(dev), '--eval-store', 'auto', '--impure', '-f', DERIVATIONS, '--argstr name during --arg sleep 10 --arg input', q('{name = "during-input";}'), '--no-link', '--print-out-paths'))
                alpha.wait_until_succeeds("pgrep -f '[e]cho during '", timeout=60)
                alpha.succeed("nix-store --gc > /dev/null")
                status, output = spawned(beta, "during")
                assert status == 0, output
                alpha.succeed(f"test -e {kept}")

            with subtest("a recovery set restored into a store of its own"):
                alpha.succeed("nix-grpc-store-ops export store /var/backup/store")
                # As the README restores and checks it.
                alpha.succeed(nix("copy", "--no-check-sigs", "--from", "file:///var/backup/store/cache", "--to", "/tmp/restored", "$(jq -r '.roots[].target' /var/backup/store/roots.json)"))
                # Their contents; built on the builder, they have no signatures.
                alpha.succeed(nix("store", "verify", "--store", "/tmp/restored", "--all", "--no-trust"))
                assert "kept" in alpha.succeed(nix("store", "cat", "--store", "/tmp/restored", kept))
                saved = json.loads(alpha.succeed("cat /var/backup/store/roots.json"))
                assert saved["version"] == 1 and saved["roots"][0]["name"] == "kept", saved
                # Restore the path and root into the original store.
                alpha.succeed("systemctl stop store")
                alpha.succeed("nix-grpc-store-ops unpin store kept")
                alpha.succeed(nix("store", "delete", q(kept)))
                alpha.fail(f"test -e {q(kept)}")
                alpha.succeed("nix-grpc-store-ops import store /var/backup/store --no-check-sigs")
                assert "kept" in alpha.succeed(f"cat {q(kept)}")
                assert json.loads(alpha.succeed("nix-grpc-store-ops roots store"))[0]["target"] == kept
                alpha.succeed("systemctl start store")

            with subtest("a stop waits for the builds that clients came for"):
                # The mesh holds a sole instance's stop for up to its lease
                # TTL before the daemon is told, which the build outlasts.
                spawn(beta, "drained", nix('build', '--store', q(dev), '--eval-store', 'auto', '--impure', '-f', DERIVATIONS, '--argstr name drained --arg sleep 30', '--no-link'))
                alpha.wait_until_succeeds("pgrep -f '[e]cho drained '", timeout=60)
                alpha.succeed("systemctl stop store")
                status, output = spawned(beta, "drained")
                assert status == 0, output
                alpha.succeed("journalctl -u store --invocation=0 | grep -Eq 'event=drain_done outcome=drained waited_s=([5-9]|[1-9][0-9])'")
                # Without retries, a client learns at once that the store is away.
                start = time.monotonic()
                refused(beta, "nix-grpc-store nix quick store info")
                assert time.monotonic() - start < 15, time.monotonic() - start
                # Past its budget, the builds are canceled.
                isolated = grpc(ISOLATED, "ci", extra={"restart-grace": "3", "reschedule-retries": "0"})
                spawn(beta, "canceled", nix('build', '--store', q(isolated), '--eval-store', 'auto', '--impure', '-f', DERIVATIONS, '--argstr name canceled --arg sleep 60', '--arg features', q('["isolated"]'), '--no-link'))
                alpha.wait_until_succeeds("pgrep -f '[e]cho canceled '", timeout=60)
                alpha.succeed("systemctl stop isolated")
                alpha.succeed("journalctl -u isolated | grep -q 'event=drain_timeout'")
                alpha.succeed("journalctl -u isolated | grep -q 'event=drain_done outcome=canceled'")
                status, output = spawned(beta, "canceled")
                assert status != 0, output

            with subtest("without its nix-daemon, a builder takes no work and stays"):
                alpha.succeed("systemctl start store")
                alpha.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/store", timeout=60)
                pid = alpha.succeed("systemctl show store -P MainPID").strip()
                alpha.succeed("systemctl stop nix-daemon.socket nix-daemon.service")
                alpha.wait_until_succeeds("nix-grpc-store-ops status store | jq -e '.[0].unavailable | any(test(\"local_daemon\"))'", timeout=60)
                assert alpha.succeed("systemctl show store -P MainPID").strip() == pid
                alpha.succeed("systemctl start nix-daemon.socket")
                alpha.wait_until_succeeds("nix-grpc-store-ops status store | jq -e '.[0].unavailable == []'", timeout=60)
                status = json.loads(alpha.succeed("nix-grpc-store-ops status store"))[0]
                assert status["serving"] == "serving" and status["active"] == "active", status
                assert 'worker="local-builder"' in status["version"], status
          '';
      });
    };
}
