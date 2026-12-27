# Exercise the deployed gateway and its companion across NixOS generations.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    policy = tag: {
      mode = "block";
      crs = false;
      requestBody = false;
      responseBody = false;
      beforeCRS = [];
      afterCRS = [
        ''SecRule REQUEST_HEADERS:X-Revision "@streq ${tag}" "id:11001,phase:1,deny,status:403,log"''
        ''SecRule RESPONSE_HEADERS:X-Revision "@streq ${tag}" "id:11002,phase:3,deny,status:403,log"''
      ];
    };
    manifest = settings:
      pkgs.writeText "coraza-registry.json" (builtins.toJSON {
        policies.${top.idr-lib.hashJSON settings} = settings;
        callerGroups = {};
      });
    currentManifest = manifest (policy "first");
    invalidManifest = manifest (policy "first" // {afterCRS = ["ThisIsNotASecLangDirective"];});
    collectedManifest = manifest (policy "first" // {files."rules.conf" = "/run/collected.conf";});
    replicaId = "555555555555";
    # Requests to both routes in turn. The policy refuses the origin's answer to
    # the inspected one. Whatever stops the gateway itself also fails the plain
    # request before or after it.
    client = pkgs.writeText "coraza-lifecycle-client.py" ''
      import http.client
      import time
      import urllib.error
      import urllib.request

      def status(path):
          try:
              with urllib.request.urlopen(f"http://127.0.0.1:8080{path}", timeout=10) as response:
                  return response.status
          except urllib.error.HTTPError as error:
              return error.code
          except (OSError, http.client.HTTPException) as error:
              return type(error).__name__

      before = status("/plain")
      while True:
          inspected, after = status("/refused"), status("/plain")
          alone = inspected != 403 and before == after == 200
          print("inspected alone" if alone else "both", inspected, after, flush=True)
          before = after
          time.sleep(0.05)
    '';
    origin = pkgs.writeText "coraza-lifecycle-origin.py" ''
      import time
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
      from pathlib import Path

      directory = Path("/run/coraza-test-origin")

      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              if self.path == "/hold":
                  (directory / "started").touch()
                  deadline = time.monotonic() + 180
                  while not (directory / "release").exists():
                      if time.monotonic() >= deadline:
                          self.send_error(504)
                          return
                      time.sleep(0.1)
              self.send_response(200)
              self.send_header("Content-Length", "2")
              if self.path in ("/hold", "/refused"):
                  self.send_header("X-Revision", "first")
              self.end_headers()
              self.wfile.write(b"ok")

      ThreadingHTTPServer(("127.0.0.1", 8081), Handler).serve_forever()
    '';
  in {
    checks.coraza-lifecycle = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "coraza-lifecycle";

      nodes.alpha = {pkgs, ...}: let
        gateway = {
          imports = [top.self.modules.service.agentgateway-server];
          idr.mesh.units = ["origin"];
          idr.agentgateway-server = {
            gateways.default.port = 8080;
            routes = [
              {
                name = "app";
                policies.timeout.requestTimeout = "180s";
                backends = [{host = "127.0.0.1:8081";}];
              }
            ];
          };
          systemd.services.origin.serviceConfig = {
            DynamicUser = true;
            ExecStart = "${lib.getExe pkgs.python3} ${origin}";
          };
        };
        replica = {
          imports = [gateway];
          idr.mesh = {
            id = replicaId;
            peers.${replicaId}.psk = meshFixture.secret "psk";
            rolling = {
              enable = true;
              drainSeconds = 2;
            };
          };
          idr.agentgateway-server = {
            routes = [
              {
                name = "plain";
                matches = [{path.exact = "/plain";}];
                backends = [{host = "127.0.0.1:8081";}];
              }
            ];
            coraza.routes.app = policy "first";
          };
        };
        replicas = ["replica-1" "replica-2"];
      in {
        environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-coraza];
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/invalid-cert 0400 root root - ${pkgs.writeText "invalid-cert" "invalid"}"
        ];
        system.services =
          {
            gateway = {
              imports = [gateway];
              idr.mesh.id = "444444444444";
              systemd.services.origin.serviceConfig.RuntimeDirectory = "coraza-test-origin";
            };
          }
          // lib.genAttrs replicas (_: replica);
        specialisation = let
          protect = tag: {system.services.gateway.idr.agentgateway-server.coraza.routes.app = policy tag;};
        in {
          first.configuration = protect "first";
          second.configuration = protect "second";
          port.configuration.system.services = lib.genAttrs replicas (_: {idr.coraza.port = 1022;});
          restart.configuration.system.services = lib.genAttrs replicas (_: {
            idr.coraza.port = 1021;
            systemd.service.environment.CORAZA_TEST_GENERATION = "restart";
          });
          # The processor accepts the new revision, but the gateway cannot
          # use a certificate whose contents are only available on the VM.
          refused.configuration = {
            imports = [(protect "second")];
            system.services.gateway.idr.agentgateway-server.gateways.invalid = {
              port = 8443;
              protocol = "HTTPS";
              tls = {
                cert = meshFixture.secret "invalid-cert";
                key = meshFixture.secret "invalid-cert";
              };
            };
          };
        };
      };

      testScript = ''
        ${meshFixture.script}

        def deployment(generation):
            directory = "/run/booted-system"
            if generation:
                directory += "/specialisation/" + generation
            return directory + "/bin/switch-to-configuration test"

        def request_status(tag):
            return inside(f"curl --noproxy '*' -sS -o /dev/null -w '%{{http_code}}' "
                          f"--max-time 10 -H 'X-Revision: {tag}' http://127.0.0.1:8080/", "gateway")

        def expect(first, second):
            for tag, status in (("first", first), ("second", second)):
                assert alpha.succeed(request_status(tag)).strip() == str(status)

        alpha.start()
        alpha.wait_for_unit("gateway.service")
        alpha.wait_for_unit("gateway-origin.service")
        alpha.wait_until_succeeds("test \"$(" + request_status("first") + ")\" = 200")

        with subtest("enable the first route on a serving gateway"):
            alpha.fail("systemctl is-active --quiet gateway-coraza.service")
            # An existing installation has the previous processor's flat
            # registry. Its formerly active rule is invalid on this engine.
            state = "/var/lib/private/idr-coraza-gateway"
            previous = alpha.succeed("sha256sum ${invalidManifest}").split()[0]
            alpha.succeed(f"install -d -m 0700 {state} && cp ${invalidManifest} {state}/{previous}.json && "
                          f"echo {previous} > {state}/current")
            alpha.succeed(deployment("first"), timeout=180)
            alpha.wait_for_unit("gateway-coraza.service")
            engine = "${builtins.hashString "sha256" (lib.getExe top.self.packages.${pkgs.pkgsLinux.stdenv.hostPlatform.system}.idr-coraza)}"
            alpha.succeed(f"test -f {state}/engines/{engine}/current && test -f {state}/{previous}.json")
            expect(403, 200)

        with subtest("reject an invalid rule and retain the current revision"):
            alpha.succeed("idr-coraza load --control /run/idr-coraza-gateway/control ${currentManifest}")
            alpha.fail("idr-coraza check ${invalidManifest}")
            alpha.fail("idr-coraza load --control /run/idr-coraza-gateway/control ${invalidManifest}")
            expect(403, 200)

        with subtest("reject a gateway deployment after loading its candidate policy"):
            alpha.fail(deployment("refused"), timeout=180)
            expect(403, 200)

        with subtest("change the rules while an earlier exchange waits for response headers"):
            alpha.succeed("systemd-run --unit=coraza-open-request --property=StandardOutput=file:/run/coraza-held-response "
                          + inside("/run/current-system/sw/bin/curl --noproxy '*' -siS --max-time 180 http://127.0.0.1:8080/hold", "gateway"))
            alpha.wait_for_file("/run/coraza-test-origin/started", timeout=30)
            alpha.succeed(deployment("second"), timeout=180)
            expect(200, 403)
            alpha.succeed("touch /run/coraza-test-origin/release")
            alpha.wait_until_succeeds("grep -F 'HTTP/1.1 403' /run/coraza-held-response", timeout=30)

        with subtest("restore the active revision after a companion restart and roll back the gateway"):
            # A file of a saved policy that is garbage collected meanwhile.
            alpha.succeed("touch /run/collected.conf && idr-coraza load --control /run/idr-coraza-gateway/control ${collectedManifest} && "
                          "rm /run/collected.conf")
            alpha.succeed("systemctl restart gateway-coraza.service")
            alpha.wait_until_succeeds("test \"$(" + request_status("second") + ")\" = 403")
            expect(200, 403)
            alpha.succeed(deployment("first"), timeout=180)
            expect(403, 200)

        with subtest("remove the last attachment"):
            alpha.succeed(deployment(None), timeout=180)
            expect(200, 200)
            alpha.wait_until_fails("systemctl is-active --quiet gateway-coraza.service")

        replicas = ["replica-1", "replica-2"]
        unit = lambda name, value: alpha.succeed(f"systemctl show --value --property={value} {name}.service").strip()

        def ask():
            for name in replicas:
                alpha.succeed(f"systemd-run --collect --unit=client-{name} --property=StandardOutput=truncate:/run/client-{name} "
                              f"$(command -v ip) netns exec idr-mesh-{name} ${lib.getExe pkgs.python3} ${client}")
                alpha.wait_until_succeeds(f"tail -1 /run/client-{name} | grep -Fx 'both 403 200'", timeout=30)

        def answers(name):
            # The line after these can hold an answer from before this call.
            printed = int(alpha.succeed(f"wc -l < /run/client-{name}"))
            alpha.wait_until_succeeds(f"tail -n +{printed + 2} /run/client-{name} | grep -Fx 'both 403 200'", timeout=30)
            alpha.succeed(f"systemctl stop client-{name}.service")
            return alpha.succeed(f"cat /run/client-{name}").splitlines()

        with subtest("change the processor's port without a failed request or a restart of the gateway"):
            for name in replicas:
                wait_registered(alpha, name)
                alpha.wait_until_succeeds(f"jq -e .ready /run/idr-mesh-readiness/{name}/status.json", timeout=60)
            before = {name: unit(name, "InvocationID") for name in replicas}
            ask()
            alpha.succeed(deployment("port"), timeout=180)
            for name in replicas:
                seen = answers(name)
                assert set(seen) == {"both 403 200"}, (name, set(seen))
                assert unit(name, "InvocationID") == before[name]
                ports = f"ip netns exec idr-mesh-{name} ss -ltnH | grep -F 127.0.0.1:"
                alpha.succeed(ports + "1022", ports + "1023")
                # What the reload does itself after 15 minutes.
                alpha.succeed(f"idr-coraza applied --control /run/idr-coraza-{name}/control")
                alpha.succeed(ports + "1022")
                alpha.fail(ports + "1023")

        with subtest("requests wait for the next processor when one dies"):
            ask()
            for name in replicas:
                alpha.succeed(f"kill -KILL $(pgrep -P {unit(name + '-coraza', 'MainPID')})")
            for name in replicas:
                # The client has one request in flight.
                failed = [line for line in answers(name) if line != "both 403 200"]
                assert len(failed) <= 1, (name, failed)

        with subtest("the earlier processor serves each replica until its own turn to restart"):
            ask()
            alpha.succeed(deployment("restart"), timeout=180)
            for name in replicas:
                seen = answers(name)
                # Its own restart shows that the client was asking throughout.
                assert unit(name, "InvocationID") != before[name] and any("URLError" in line for line in seen), (name, set(seen))
                assert not any("inspected alone" in line for line in seen), (name, set(seen))
      '';
    });
  };
}
