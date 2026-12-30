top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.grafana-image-renderer = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      grafanaId = "9a9a9a9a9a9a";
      rendererId = "9a9a9a9a9a9b";
      old = lib.concatStrings (lib.replicate 4 "retiringToken001");
      next = lib.concatStrings (lib.replicate 4 "replacementKey02");
      url = "http://${rendererId}.mesh:8081";
      renderer = retired: {config, ...}: {
        imports = [top.self.modules.service.grafana-image-renderer];
        idr.mesh.id = rendererId;
        idr.mesh.rolling.enable = true;
        idr.secrets.next.template = next;
        idr.grafana-image-renderer = {
          clients.dash = {
            meshId = grafanaId;
            psk.exec = "printf %s ${meshFixture.psk}";
            token.template =
              if retired
              then next
              else old;
          };
          settings.server.auth-token = lib.optional (!retired) config.idr.secrets.next;
        };
      };
    in {
      name = "grafana-image-renderer";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];

      nodes.alpha = {
        virtualisation.memorySize = lib.mkForce 2048;
        system.services.grafana = {config, ...}: {
          imports = [
            top.self.modules.service.grafana
            nodes.beta.system.services.renderer.idr.grafana-image-renderer.clients.dash.module
          ];
          idr.mesh.id = grafanaId;
          idr.secrets.key.template = "public-test-grafana-key";
          idr.secrets.admin.template = "public-test-grafana-password";
          idr.grafana = {
            settings = {
              server = {
                root_url = "https://grafana.example.test/grafana/";
                domain = "grafana.example.test";
                serve_from_sub_path = true;
                enforce_domain = true;
              };
              security = {
                secret_key = config.idr.secrets.key;
                admin_password = config.idr.secrets.admin;
              };
            };
            dashboards.report.file = builtins.toFile "report.json" (builtins.toJSON {
              title = "Report";
              panels = [
                {
                  id = 1;
                  type = "text";
                  title = "Status";
                  datasource = {
                    type = "grafana";
                    uid = "-- Grafana --";
                  };
                  options = {
                    mode = "markdown";
                    content = "# All systems operational";
                  };
                  gridPos = {
                    x = 0;
                    y = 0;
                    w = 12;
                    h = 8;
                  };
                }
              ];
            });
          };
        };
        specialisation.rotated.configuration.system.services.grafana = {config, ...}: {
          idr.secrets.next.template = next;
          idr.grafana.settings.rendering.renderer_token = lib.mkForce config.idr.secrets.next;
        };
      };

      nodes.beta = {
        virtualisation.memorySize = lib.mkForce 4096;
        system.services.renderer = renderer false;
        specialisation.retired.configuration.system.services.renderer = lib.mkForce (renderer true);
      };

      testScript = ''
        ${meshFixture.script}
        import base64
        import struct
        from concurrent.futures import ThreadPoolExecutor
        from datetime import timedelta

        old = "${old}"
        new = "${next}"
        curl = "curl --noproxy '*' --silent --show-error "
        def grafana(path):
            return inside(curl + "--fail --max-time 85 -u admin:public-test-grafana-password "
                          f"-H 'Host: grafana.example.test' 'http://127.0.0.1:3000/grafana/{path}'", "grafana")

        def status(token):
            # A valid token gets as far as the missing URL check.
            cmd = curl + "--max-time 5 -o /dev/null -w '%{http_code}' -H @- '${url}/render?renderKey=private-marker'"
            return int(alpha.succeed(f"echo 'X-Auth-Token: {token}' | " + inside(cmd, "grafana")))

        def ready():
            alpha.wait_for_unit("grafana-provision.service", timeout=timedelta(seconds=100))
            alpha.wait_until_succeeds(grafana("api/dashboards/uid/report") + " >/dev/null", timeout=timedelta(seconds=45))
            alpha.wait_until_succeeds(inside(curl + "--fail --max-time 5 ${url}/healthz", "grafana"), timeout=timedelta(seconds=45))

        panel = "render/d-solo/report/report?panelId=1&orgId=1&width=1200&height=640&encoding=png&timeout=75"
        def render():
            alpha.succeed(grafana(panel) + " > /tmp/report.png", timeout=timedelta(seconds=95))
            header = base64.b64decode(alpha.succeed("head -c 24 /tmp/report.png | base64"))
            assert header[:8] == bytes.fromhex("89504e470d0a1a0a"), header
            assert struct.unpack(">II", header[16:24]) == (1200, 640), header
            # A screenshot of a sign-in page would also be a valid PNG.
            alpha.succeed(grafana("metrics") + """ | grep -E '^grafana_rendering_user_lookup_duration_milliseconds_count[{].*success="true".*[}] [1-9]'""")

        setup_mesh()
        ready()
        with subtest("the mesh client needs a renderer credential"):
            assert status("-") == 401
            assert status(old) == status(new) == 400
            alpha.fail(inside(curl + "--fail --max-time 3 ${url}/healthz"))
            beta.succeed("journalctl --sync")
            journal = beta.succeed("journalctl -u renderer -b -o cat")
            for secret in (old, new, "private-marker"):
                assert secret not in journal

        with subtest("sandboxed Chromium renders a private Grafana panel under its URL prefix"):
            security = beta.succeed("systemd-analyze security --no-pager --threshold=18 renderer.service")
            print(security.splitlines()[-1])
            with ThreadPoolExecutor(1) as pool:
                result = pool.submit(render)
                beta.wait_until_succeeds("pgrep -of ' [-]-type=renderer( |$)'", timeout=timedelta(seconds=50))
                child = beta.succeed("pgrep -of ' [-]-type=renderer( |$)'").strip()
                parent = beta.succeed("systemctl show -P MainPID renderer.service").strip()
                beta.succeed(
                    f"grep -Eq '^Uid:[[:space:]]+[1-9]' /proc/{parent}/status",
                    f"grep -q renderer.service /proc/{child}/cgroup",
                    f"test ! /proc/{child}/ns/pid -ef /proc/{parent}/ns/pid",
                    f"grep -Eq '^Seccomp:[[:space:]]+2$' /proc/{child}/status",
                )
                beta.fail(f"grep -zqx -- --no-sandbox /proc/{child}/cmdline")
                result.result()
            metrics = inside(curl + "--fail http://127.0.0.1:8081/metrics", "renderer")
            beta.succeed(metrics + """ | grep -E '^http_render_browser_request_duration_count[{].*result="success".*[}] [1-9]'""")

        with subtest("retiring the first token lets an accepted render finish"):
            switch = "/run/booted-system/specialisation/{}/bin/switch-to-configuration test"
            alpha.succeed(switch.format("rotated"), timeout=timedelta(seconds=100))
            ready()
            with ThreadPoolExecutor(1) as pool:
                result = pool.submit(render)
                # Let the second browser finish its DevTools handshake before pausing it.
                connected = metrics + """ | grep -E '^browser_action_duration_count[{].*action="trackProcess".*[}] 2$'"""
                browser = f"-P {parent} -f chromium"
                beta.wait_until_succeeds(connected + " && pkill -STOP " + browser, timeout=timedelta(seconds=30))
                try:
                    beta.succeed("systemd-run --unit=retire --property=Type=oneshot --remain-after-exit --no-block " + switch.format("retired"))
                    beta.wait_until_succeeds("jq -e '.phase == \"draining\"' /run/idr-mesh-roll/renderer/result.json", timeout=timedelta(seconds=40))
                    beta.succeed(metrics + " | grep -Fx 'http_requests_in_flight 1'")
                finally:
                    beta.succeed("pkill -CONT " + browser)
                result.result()
            beta.wait_for_unit("retire.service", timeout=timedelta(seconds=100))
            ready()
            assert status(old) == 401
            assert status(new) == 400
            render()

        with subtest("an unreachable renderer leaves no signed session in the journal"):
            beta.succeed("systemctl stop renderer")
            alpha.fail(grafana(panel) + " >/dev/null")
            alpha.succeed("journalctl --sync")
            alpha.fail("journalctl -u grafana -b -o cat | grep -q 'renderKey='")
      '';
    });
  };
}
