# The local leg of telemetry on one machine of the mesh fixture, without a
# real collector: the test collector's namespace reaches the declared ports of
# a mesh workload and of a service outside the mesh, and their programs reach
# the collector's namespace with OTLP, through nothing else.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.telemetry-handoff = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      nodePkgs = config.node.pkgs;
      busybox = lib.getExe nodePkgs.busybox;
      alpha = config.nodes.alpha;
      inventory = alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory;
      page = name: text: nodePkgs.writeTextDir name text;
      shopPages = nodePkgs.linkFarm "shop-pages" {
        metrics = nodePkgs.writeText "metrics" "shop_requests_total 7\n";
        admin = nodePkgs.writeText "admin" "private";
        updated = nodePkgs.writeText "updated" "updated";
        "debug/pprof/allocs" = nodePkgs.writeText "allocs" "allocations";
        "debug/pprof/profile" = nodePkgs.writeText "profile" "cpu";
      };
      openssl = lib.getExe nodePkgs.openssl;
      certificate = nodePkgs.runCommand "test-scrape-certificate" {} ''
        mkdir "$out"
        ${openssl} req -x509 -newkey rsa:2048 -nodes -days 3650 \
          -subj /CN=metrics.test -addext subjectAltName=DNS:metrics.test \
          -keyout "$out/key.pem" -out "$out/cert.pem"
      '';
      secure = serverName: {
        format = "prometheus";
        tcp = {
          port = 9102;
          tls = {
            inherit serverName;
            caFile = "${certificate}/cert.pem";
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "telemetry-handoff";

      nodes.alpha = {
        imports = [
          (lib.modules.importApply ./collector.nix {
            inherit top;
            meshId = "7e1e00000001";
          })
        ];
        # A workload with a declared port and an undeclared one, pushing
        # traces and writing a metrics file.
        specialisation.retired.configuration.system.services.shop.systemd.service.enable = false;
        specialisation.updated.configuration.system.services = {
          shop.idr.telemetry.metrics.app.tcp.path = "/updated";
          helper = {
            idr.network.join = "shop";
            process.argv = [busybox "httpd" "-f" "-p" "127.0.0.1:9105" "-h" (page "metrics" "helper_total 7\n")];
            systemd.service.serviceConfig.DynamicUser = true;
            idr.telemetry = {
              metrics.app = {
                format = "prometheus";
                tcp.port = 9105;
              };
              traces.spans = {};
            };
          };
        };
        system.services.shop = {
          imports = [top.self.modules.service.mesh];
          idr.mesh = {
            id = "555555555555";
            units = ["admin"];
          };
          process.argv = [busybox "httpd" "-f" "-p" "127.0.0.1:9100" "-h" shopPages];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "shop";
          };
          systemd.services.admin.serviceConfig = {
            DynamicUser = true;
            ExecStart = "${busybox} httpd -f -p [::]:9200 -h ${page "index.html" "admin"}";
          };
          idr.telemetry = {
            metrics.app = {
              format = "prometheus";
              tcp.port = 9100;
            };
            profiles.runtime.tcp.port = 9100;
            metrics.status = {
              format = "prometheus";
              file = "/run/shop/status.prom";
            };
            traces.spans = {};
          };
        };
        systemd.services.test-https = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${openssl} s_server -quiet -www -accept 127.0.0.1:9102 -cert ${certificate}/cert.pem -key ${certificate}/key.pem";
          };
        };
        systemd.services.test-mutual = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${openssl} s_server -quiet -www -accept 127.0.0.1:9103 -cert ${certificate}/cert.pem -key ${certificate}/key.pem -CAfile ${certificate}/cert.pem -Verify 1 -verify_return_error";
          };
        };
        idr.telemetry.sources = {
          mutual.metrics.app = lib.recursiveUpdate (secure "*.test") {
            tcp = {
              port = 9103;
              tls.client = {
                cert = meshFixture.secret "client.crt";
                certKey = meshFixture.secret "client.key";
              };
            };
          };
          trusted.metrics.app = secure "metrics.test";
          mismatch.metrics.app = secure "other.test";
          untrusted.metrics.app = {
            format = "prometheus";
            tcp = {
              port = 9102;
              tls.serverName = "metrics.test";
            };
          };
        };
        # A service outside the mesh, in the root namespace.
        system.services.plain = {
          process.argv = [busybox "httpd" "-f" "-p" "127.0.0.1:9101" "-h" (page "metrics" "plain_requests_total 3\n")];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "plain";
          };
          idr.telemetry = {
            metrics.app = {
              format = "prometheus";
              tcp.port = 9101;
            };
            metrics.status = {
              format = "prometheus";
              file = "/run/plain/status.prom";
            };
            logs.events = {};
          };
        };
      };

      testScript = let
        # Both start at boot, as every modular service does by default.
        boot = lib.all (name: alpha.systemd.services.${name}.wantedBy == ["multi-user.target"]) ["telemetry-collector" "shop" "plain"];
        values = {
          inherit inventory;
          shared = let
            services = alpha.specialisation.updated.configuration.system.services;
            sources = services.telemetry-collector.idr.telemetry.collector.inventory.sources;
          in
            lib.genAttrs ["shop" "helper"] (name: {
              push = services.${name}.idr.telemetry.otlp.grpc;
              receiver = sources.${name}.otlp.grpc;
              pull = sources.${name}.metrics.app.address;
            });
          shopSocket = lib.head alpha.systemd.sockets.${lib.findFirst (lib.hasPrefix "idr-telemetry-pull-shop-") null (lib.attrNames alpha.systemd.sockets)}.listenStreams;
          sockets = lib.filter (lib.hasPrefix "idr-telemetry-") (lib.attrNames alpha.systemd.sockets);
          otlp = lib.genAttrs ["shop" "plain"] (name: {inherit (alpha.system.services.${name}.idr.telemetry.otlp) grpc http;});
        };
      in
        assert boot;
        # One pull socket per listener and source, and two OTLP listeners per pushing source.
        assert lib.length (lib.filter (name: lib.hasPrefix "idr-telemetry-pull-" name && !lib.hasPrefix "idr-telemetry-pull-idr-etcd-" name) values.sockets) == 7;
        assert lib.all (source:
          lib.all (port:
            lib.any (lib.hasPrefix "idr-telemetry-push-${source}-${toString port}-") values.sockets)
          (
            if source == "shop"
            then [4317 4318]
            else [1017 1018]
          )) ["shop" "plain" "idr-networkd"];
          meshFixture.script
          + ''
            telemetry = json.load(open("${nodePkgs.writeText "telemetry-handoff.json" (builtins.toJSON values)}"))
            sources = telemetry["inventory"]["sources"]
            otlp = telemetry["otlp"]
            busybox = "${busybox}"
            curl = "curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 "
            namespaces = {
                "collector": "idr-mesh-telemetry-collector",
                "shop": "idr-mesh-shop",
                "app": "idr-mesh-app",
            }

            def within(namespace, command):
                return command if namespace is None else f"ip netns exec {namespaces[namespace]} {command}"

            def sockets(source=None):
                return [
                    f"{name}.socket" for name in telemetry["sockets"]
                    if source is None or name.startswith((f"idr-telemetry-pull-{source}-", f"idr-telemetry-push-{source}-"))
                ]

            def invocation(unit):
                return alpha.succeed(f"systemctl show {unit} --property=InvocationID --value").strip()

            def pulled(source, name="app"):
                return alpha.succeed(within("collector", curl + f"http://{sources[source]['metrics'][name]['address']}/metrics"))

            # Receivers in the collector's namespace, at each source's push
            # address, which answer with the source's name.
            def receive():
                alpha.execute("pkill -f 'httpd -p 127\\.'")
                for source in ["shop", "plain"]:
                    alpha.succeed(f"mkdir -p /tmp/receiver-{source} && echo {source} > /tmp/receiver-{source}/marker")
                    for protocol in ["grpc", "http"]:
                        alpha.succeed(within("collector", f"{busybox} httpd -p {sources[source]['otlp'][protocol]} -h /tmp/receiver-{source}") + " < /dev/null > /dev/null 2>&1")

            def pushed(source, protocol, address=None):
                namespace = "shop" if source == "shop" else None
                target = address or otlp[source][protocol]
                return alpha.succeed(within(namespace, curl + f"http://{target}/marker")).strip()

            def legs_work():
                assert pulled("shop").strip() == "shop_requests_total 7"
                assert pulled("plain").strip() == "plain_requests_total 3"
                for protocol in ["grpc", "http"]:
                    assert pushed("shop", protocol) == "shop"
                    assert pushed("plain", protocol) == "plain"

            alpha.start()

            with subtest("the legs start at boot, without an ordering cycle"):
                # Check the fixture's sockets independently of other sources
                # the machine enables, such as network reconciliation traces.
                for source in ("shop", "plain"):
                    assert len(sockets(source)) == 3
                for source in ("trusted", "untrusted", "mismatch", "mutual", "network"):
                    assert len(sockets(source)) == 1
                for unit in ["telemetry-collector", "idr-telemetry-scrape", "shop", "plain"]:
                    alpha.wait_for_unit(f"{unit}.service")
                for socket in sockets():
                    alpha.wait_for_unit(socket)
                alpha.succeed("! journalctl -b --no-pager -o cat | grep -i 'ordering cycle'")
                alpha.succeed("systemctl start app.service")
                alpha.wait_for_unit("app.service")

            with subtest("the collector's namespace reaches a declared port at the inventory's address"):
                alpha.wait_until_succeeds(within("collector", curl + f"http://{sources['shop']['metrics']['app']['address']}/metrics"), timeout=30)
                assert pulled("shop").strip() == "shop_requests_total 7"
                assert pulled("plain").strip() == "plain_requests_total 3"

            with subtest("the same listener serves only the declared scrapes"):
                url = "http://" + sources["shop"]["metrics"]["app"]["address"]
                assert alpha.succeed(within("shop", curl + "http://127.0.0.1:9100/admin")) == "private"
                for path, expected in [("allocs", "allocations"), ("profile?seconds=14", "cpu")]:
                    assert alpha.succeed(within("collector", curl + url + "/debug/pprof/" + path)) == expected
                for denied in ["/admin", "/metrics?extra=1", "/debug/pprof/", "/debug/pprof/profile?seconds=99", "/metrics -X POST"]:
                    code = alpha.succeed(within("collector", f"curl -s -o /dev/null -w '%{{http_code}}' {url}{denied}"))
                    assert code == "403", (denied, code)

            with subtest("HTTPS scrapes require a trusted issuer and the declared name"):
                alpha.wait_for_unit("test-https.service")
                assert "s_server" in pulled("trusted")
                for source in ["mismatch", "untrusted"]:
                    address = sources[source]["metrics"]["app"]["address"]
                    alpha.fail(within("collector", curl + f"http://{address}/metrics"))

            with subtest("client certificates arrive late and renew without stopping the gateway"):
                gateway = invocation("idr-telemetry-scrape.service")
                alpha.wait_for_unit("test-mutual")
                mutual_url = "http://" + sources["mutual"]["metrics"]["app"]["address"] + "/metrics"
                alpha.fail(within("collector", curl + mutual_url))
                for user in ("first-monitor", "second-monitor"):
                    alpha.succeed(
                        f"cd /run/mesh-test-secrets && umask 027 && ${openssl} req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN={user} -out client.csr -keyout client.key && "
                        "${openssl} x509 -req -in client.csr -CA ${certificate}/cert.pem -CAkey ${certificate}/key.pem -out client.crt -days 1",
                        "chmod 0440 /run/mesh-test-secrets/client.key && systemctl reload mesh-test-secrets.target",
                    )
                    alpha.wait_until_succeeds(within("collector", curl + mutual_url) + f" | grep {user}", timeout=30)
                    assert invocation("idr-telemetry-scrape.service") == gateway

            with subtest("programs push through their legs into the collector's namespace"):
                receive()
                assert otlp["shop"]["grpc"] == "localhost:4317"
                for address in ["127.0.0.1:4317", "[::1]:4317", "localhost:4318"]:
                    assert pushed("shop", "grpc", address) == "shop"
                for protocol in ["grpc", "http"]:
                    assert pushed("plain", protocol) == "plain"

            with subtest("nothing else crosses"):
                shop_pull = sources["shop"]["metrics"]["app"]["address"].rsplit(":", 1)[0]
                # The workload's undeclared port answers in its namespace only.
                alpha.succeed(within("shop", curl + "http://127.0.0.1:9200/"))
                alpha.fail(within("collector", curl + f"http://{shop_pull}:9200/"))
                # Even in the collector namespace, only the gateway can use the
                # Unix socket that bypasses the HTTP policy.
                pid = alpha.succeed("systemctl show -p MainPID --value telemetry-collector.service").strip()
                uid = alpha.succeed(f"stat -c %u /proc/{pid}").strip()
                raw = curl + "--unix-socket " + telemetry["shopSocket"] + " http://localhost/admin"
                assert alpha.succeed(raw) == "private"
                alpha.fail(within("collector", f"setpriv --reuid={uid} --regid={uid} --clear-groups " + raw))
                # The pull listeners are in the collector's namespace only.
                for namespace in [None, "shop", "app"]:
                    for source in ["shop", "plain"]:
                        alpha.fail(within(namespace, curl + f"http://{sources[source]['metrics']['app']['address']}/metrics"))
                # A workload's push sockets are in its namespace only.
                for namespace in [None, "collector", "app"]:
                    alpha.fail(within(namespace, curl + "http://127.0.0.1:4317/marker"))
                    alpha.fail(within(namespace, curl + "http://[::1]:4318/marker"))
                # A shared namespace's push sockets are in that namespace only.
                for namespace in ["collector", "shop", "app"]:
                    alpha.fail(within(namespace, curl + f"http://{otlp['plain']['grpc']}/marker"))
                # The collector's receivers are in its namespace only.
                for namespace in [None, "shop", "app"]:
                    for source in ["shop", "plain"]:
                        alpha.fail(within(namespace, curl + f"http://{sources[source]['otlp']['grpc']}/marker"))

            with subtest("the legs work again after the workload's namespace is recreated"):
                before = invocation("idr-mesh-netns@shop.service")
                alpha.succeed("systemctl stop shop.service")
                alpha.succeed("test -e /run/idr-mesh-netns/shop/namespace")
                alpha.succeed("/run/booted-system/specialisation/retired/bin/switch-to-configuration test", timeout=120)
                alpha.wait_until_succeeds("test ! -e /run/idr-mesh-netns/shop/namespace", timeout=30)
                for socket in sockets("shop"):
                    alpha.wait_until_succeeds(f"! systemctl is-active --quiet {socket}", timeout=30)
                alpha.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=120)
                alpha.wait_for_unit("shop.service")
                assert invocation("idr-mesh-netns@shop.service") != before
                for socket in sockets("shop"):
                    alpha.wait_for_unit(socket)
                alpha.wait_until_succeeds(within("collector", curl + f"http://{sources['shop']['metrics']['app']['address']}/metrics"), timeout=30)
                legs_work()

            with subtest("the collector can restart its transport in the same namespace"):
                before = alpha.succeed("stat -Lc %i /run/netns/idr-mesh-telemetry-collector").strip()
                alpha.succeed("systemctl restart idr-mesh-netns@telemetry-collector.service")
                alpha.wait_for_unit("telemetry-collector.service")
                assert alpha.succeed("stat -Lc %i /run/netns/idr-mesh-telemetry-collector").strip() == before
                for socket in sockets():
                    alpha.wait_for_unit(socket)
                receive()
                alpha.wait_until_succeeds(within("collector", curl + f"http://{sources['shop']['metrics']['app']['address']}/metrics"), timeout=30)
                legs_work()

            with subtest("root copies a metrics file with its writer's modification time"):
                copy = sources["shop"]["files"] + "/status.prom"
                alpha.succeed(
                    "printf 'shop_status 1\\n' > /run/shop/status.new",
                    "touch -d @1700000000 /run/shop/status.new",
                    "mv /run/shop/status.new /run/shop/status.prom",
                )
                alpha.wait_until_succeeds(f"test \"$(stat -c %Y {copy})\" = 1700000000", timeout=30)
                assert alpha.succeed(f"cat {copy}") == "shop_status 1\n"
                assert alpha.succeed(f"stat -c '%a %U %G' {copy}").strip() == "640 root idr-telemetry"
                assert alpha.succeed("stat -c '%a %U %G' /run/idr-telemetry").strip() == "750 root idr-telemetry"
                # A FIFO in place of the file removes its copy and holds up
                # no other.
                alpha.succeed("rm /run/shop/status.prom", "mkfifo /run/shop/status.prom")
                alpha.succeed("printf 'plain_status 2\\n' > /run/plain/status.prom")
                alpha.wait_until_succeeds(f"test ! -e {copy}", timeout=30)
                alpha.wait_until_succeeds("grep -qx 'plain_status 2' /run/idr-telemetry/files/plain/status.prom", timeout=30)

            with subtest("a scrape path changes while the gateway and workload run"):
                units = ["idr-telemetry-scrape.service", "shop.service", "telemetry-collector.service"]
                before = [invocation(unit) for unit in units]
                alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=120)
                alpha.wait_until_succeeds(within("collector", curl + url + "/updated"), timeout=30)
                alpha.fail(within("collector", curl + url + "/metrics"))
                assert before == [invocation(unit) for unit in units]

            with subtest("sources in a shared namespace have distinct push and pull endpoints"):
                shared = telemetry["shared"]
                assert shared["shop"]["push"] != shared["helper"]["push"]
                assert shared["shop"]["push"] != otlp["shop"]["grpc"]
                alpha.wait_for_unit("helper.service")
                assert alpha.wait_until_succeeds(within("collector", curl + f"http://{shared['helper']['pull']}/metrics")).strip() == "helper_total 7"
                address = shared["helper"]["receiver"]
                alpha.succeed("mkdir /tmp/receiver-helper && echo helper > /tmp/receiver-helper/marker")
                alpha.succeed(within("collector", f"{busybox} httpd -p {address} -h /tmp/receiver-helper") + " < /dev/null > /dev/null 2>&1")
                for source in ("shop", "helper"):
                    assert pushed("shop", "grpc", shared[source]["push"]) == source
          '';
    });
  };
}
