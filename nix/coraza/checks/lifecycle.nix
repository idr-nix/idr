# Exercise the deployed gateway and its companion across NixOS generations.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    coraza = import ../policy.nix {inherit lib;};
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
        policies.${coraza.revision settings} = settings;
        callerGroups = {};
      });
    currentManifest = manifest (policy "first");
    invalidManifest = manifest (policy "first" // {afterCRS = ["ThisIsNotASecLangDirective"];});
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
              if self.path == "/hold":
                  self.send_header("X-Revision", "first")
              self.end_headers()
              self.wfile.write(b"ok")

      ThreadingHTTPServer(("127.0.0.1", 8081), Handler).serve_forever()
    '';
  in {
    checks.coraza-lifecycle = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "coraza-lifecycle";

      nodes.alpha = {pkgs, ...}: {
        environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-coraza];
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/invalid-cert 0400 root root - ${pkgs.writeText "invalid-cert" "invalid"}"
        ];
        system.services.gateway = {
          imports = [top.self.modules.service.agentgateway-server];
          idr.mesh = {
            id = "444444444444";
            units = ["origin"];
          };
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
            RuntimeDirectory = "coraza-test-origin";
            ExecStart = "${lib.getExe pkgs.python3} ${origin}";
          };
        };
        specialisation = let
          protect = tag: {system.services.gateway.idr.agentgateway-server.coraza.routes.app = policy tag;};
        in {
          first.configuration = protect "first";
          second.configuration = protect "second";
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
            alpha.succeed("systemctl restart gateway-coraza.service")
            alpha.wait_until_succeeds("test \"$(" + request_status("second") + ")\" = 403")
            expect(200, 403)
            alpha.succeed(deployment("first"), timeout=180)
            expect(403, 200)

        with subtest("remove the last attachment"):
            alpha.succeed(deployment(None), timeout=180)
            expect(200, 200)
            alpha.wait_until_fails("systemctl is-active --quiet gateway-coraza.service")
      '';
    });
  };
}
