top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.nginx = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      inherit (top.self.modules.service) nginx nginx-gateways;
      inherit (pkgs) pkgsLinux;
      web = "bbbbbbbbbbbb";
      orders = "444444444444";
      psk.exec = "printf %s ${meshFixture.psk}";
      contribute = name: port: {
        mesh = {
          id = web;
          inherit psk;
          upstreams.${name} = {inherit port;};
        };
        settings.http.server.site.location."/${name}/".proxy_pass = "http://${name}/";
      };
      certificate = version: {
        sopsFile = ../../envoy/checks/fixtures + "/vault-${version}.enc.json";
        key = "tls-vault_cert_pem";
      };
      updated.system.services.web.idr.nginx.settings.http.server.site.location = {
        revised.priority = lib.mkForce 100;
        revised.return = lib.mkForce "200 second";
        "/gone" = lib.mkForce null;
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "nginx";

      nodes.alpha = {
        config,
        nodes,
        ...
      }: {
        environment.systemPackages = [pkgsLinux.openssl];
        system.services = {
          ordinary = {config, ...}: {
            imports = [nginx];
            idr.secrets.tls = certificate "first";
            idr.nginx.exporter = {
              enable = true;
              port = 9114;
            };
            idr.nginx.settings.http.server.files = {
              listen = {
                plain = "127.0.0.1:80";
                secure = "127.0.0.1:8443 ssl";
              };
              root = pkgsLinux.writeTextDir "index.html" "ordinary";
              ssl_certificate = config.idr.secrets.tls;
              ssl_certificate_key = config.idr.secrets.tls;
            };
          };
          app = {
            imports = [nginx-gateways];
            idr.mesh.peers.${web} = {inherit psk;};
            idr.nginx.gateways.local.settings.http.server.shared.location."/".proxy_pass = "http://[::1]:8080";
          };
          joined = {
            imports = [config.system.services.app.idr.nginx.gateways.local.module];
            idr.network.join = "app";
            idr.nginx.exporter.enable = true;
            idr.nginx.settings.http.server.shared.listen = "127.0.0.1:80";
          };
          web = {
            imports = [
              nodes.beta.system.services.app.idr.nginx.gateways.frontend.module
              nodes.beta.system.services.orders.idr.nginx.gateways.frontend.module
            ];
            idr.mesh = {
              id = web;
              peers.${meshFixture.instances.alpha.id} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = 80;
                };
              };
            };
            idr.nginx.settings.http.server.site = {
              listen = "[::]:80";
              location."/".return = 404;
            };
            idr.nginx.exporter.enable = true;
          };
        };
        specialisation = {
          routes.configuration = updated;
          rotated.configuration = {
            imports = [updated];
            system.services.ordinary.idr.secrets.tls = lib.mkForce (certificate "rotated");
          };
          refused.configuration = {
            imports = [updated];
            # nginx -t accepts this listener, but app already owns it.
            system.services.joined.idr.nginx.settings.http.server.shared.listen.busy = "[::1]:8080";
            system.services.ordinary.idr.secrets.tls = lib.mkForce {
              sopsFile = ../../testing/fixtures/runtime-secrets/updated.enc.json;
              key = "api_token";
            };
          };
        };
      };

      nodes.beta.system.services = {
        app = {
          imports = [nginx-gateways];
          idr.nginx.gateways.frontend = contribute "beta" 8080;
        };
        orders = {
          imports = [nginx nginx-gateways];
          idr.mesh.id = orders;
          idr.nginx.settings.http.server.application = {
            listen.public = "[::]:9000";
            listen.private = "[::]:9001";
            return = "200 $server_addr";
          };
          idr.nginx.gateways.frontend = lib.mkMerge [
            (contribute "orders" 9000)
            {
              settings.http.server.site.location = {
                original = {
                  _args = "~ ^/offer$";
                  return = "200 first";
                };
                revised = {
                  _args = "~ ^/offer$";
                  priority = 1100;
                  return = "200 draft";
                };
                "/gone".return = "200 old";
              };
            }
          ];
        };
      };

      testScript =
        meshFixture.script
        + ''
          setup_mesh()
          for host, name in [(alpha, "ordinary"), (alpha, "joined"), (alpha, "web"), (beta, "orders")]:
              host.wait_for_unit(f"{name}.service")

          curl = "curl --noproxy '*' --silent --show-error --fail --max-time 4 "
          local = curl + "http://127.0.0.1:80/"
          front = "http://${web}.mesh:80"
          def get(path):
              return inside(curl + front + path)

          def expect(path, body):
              alpha.wait_until_succeeds(get(path) + f" | grep -Fx '{body}'", timeout=60)

          def master(service):
              return alpha.succeed(f"systemctl show {service} -p MainPID --value").strip()

          def workers(pid):
              return alpha.succeed(f"cat /proc/{pid}/task/{pid}/children").split()

          metrics = inside(curl + "http://127.0.0.1:9113/metrics", "web")

          def requests():
              sample = alpha.succeed(metrics).splitlines()
              assert "nginx_up 1" in sample
              return int(next(line.split()[1] for line in sample if line.startswith("nginx_http_requests_total ")))

          def subject():
              return alpha.succeed(
                  "openssl s_client -connect 127.0.0.1:8443 -servername vault.example.test </dev/null 2>/dev/null"
                  " | openssl x509 -noout -subject"
              ).strip()

          def switch(generation):
              return f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test"

          with subtest("the host, a joined service and a mesh gateway serve the same port"):
              alpha.wait_until_succeeds(local + " | grep -Fx ordinary")
              alpha.wait_until_succeeds(inside(local) + " | grep -Fx alpha")
              assert subject() == "subject=CN=first"
              expect("/beta/", "beta")
              expect("/offer", "first")
              expect("/gone", "old")
              web_pid = master("web")
              ordinary_pid = master("ordinary")
              assert len({web_pid, ordinary_pid, master("joined")}) == 3

          with subtest("each exporter uses its own private status socket"):
              alpha.wait_until_succeeds(curl + "http://127.0.0.1:9114/metrics | grep -Fx 'nginx_up 1'")
              alpha.wait_until_succeeds(metrics + " | grep -Fx 'nginx_up 1'")
              alpha.wait_until_succeeds(inside(curl + "http://127.0.0.1:9113/metrics") + " | grep -Fx 'nginx_up 1'")
              scores = alpha.succeed("systemd-analyze security --no-pager --threshold=15 ordinary-exporter.service web-exporter.service joined-exporter.service")
              print([line for line in scores.splitlines() if "exposure level" in line])
              exporter_pid = master("web-exporter")
              listener = alpha.succeed(inside("ss -Hnlt 'sport = :9113'", "web"))
              assert [line.split()[3] for line in listener.splitlines()] == ["127.0.0.1:9113"], listener
              alpha.succeed("runuser -u nobody -- " + local)
              alpha.fail("runuser -u nobody -- " + curl + "--unix-socket /run/idr-nginx-web/status/nginx.sock http://localhost/stub_status")
              alpha.fail(get("/stub_status"), get("/metrics"), inside(curl + "http://${web}.mesh:9113/metrics"))
              before_requests = requests()
              expect("/offer", "first")
              # Nginx counts the exporter scrape itself as one request.
              assert requests() >= before_requests + 2

          with subtest("only the declared direction and port of each peer are reachable"):
              lookup = inside("getent ahostsv6 ${orders}.mesh", "web")
              alpha.wait_until_succeeds(lookup)
              old = alpha.succeed(lookup).split()[0]
              expect("/orders/", old)
              beta.succeed(inside(curl + "http://[::1]:9001/", "orders"))
              alpha.fail(inside(curl + f"http://[{old}]:9001/", "web"))
              beta.wait_until_succeeds(inside("getent ahostsv6 ${web}.mesh", "orders"))
              beta.fail(inside(curl + front + "/offer", "orders"))

          with subtest("Nginx follows a replacement address without replacing a worker"):
              before = workers(web_pid)
              assert before
              beta.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/orders/instance-id",
                           "systemctl start idr-mesh-agent")
              wait_registered(beta, "orders")
              def changed(_):
                  status, output = alpha.execute(lookup)
                  return status == 0 and old not in output.split()
              retry(changed, timeout_seconds=60)
              new = alpha.succeed(lookup).split()[0]
              assert old != new
              alpha.fail(inside(curl + f"http://[{old}]:9000/", "web"))
              expect("/orders/", new)
              assert master("web") == web_pid and workers(web_pid) == before

          with subtest("a deployment overrides one application route and removes another"):
              before_requests = requests()
              alpha.succeed(switch("routes"), timeout=120)
              expect("/offer", "second")
              assert alpha.succeed(inside(f"curl --noproxy '*' -s -o /dev/null -w '%{{http_code}}' {front}/gone")).strip() == "404"
              expect("/orders/", new)
              expect("/beta/", "beta")
              assert master("web") == web_pid and workers(web_pid) != before
              assert master("web-exporter") == exporter_pid and requests() >= before_requests + 2

          with subtest("a certificate-only deployment reloads the existing master"):
              assert subject() == "subject=CN=first"
              alpha.succeed(switch("rotated"), timeout=120)
              retry(lambda _: subject() == "subject=CN=rotated", timeout_seconds=30)
              assert master("ordinary") == ordinary_pid

          with subtest("an invalid certificate and an occupied port both fail reload and preserve service"):
              retry(lambda _: len(workers(ordinary_pid)) == 1, timeout_seconds=30)
              before = workers(ordinary_pid)
              status, output = alpha.execute(switch("refused") + " 2>&1", timeout=120)
              assert status != 0, output
              for unit in ["ordinary", "joined"]:
                  assert f"{unit}.service" in output, output
                  assert alpha.succeed(f"systemctl show {unit} -p ReloadResult --value").strip() != "success"
              alpha.succeed("journalctl -u joined -b | grep -F 'Address already in use'", inside(local) + " | grep -Fx alpha")
              assert master("ordinary") == ordinary_pid and workers(ordinary_pid) == before
              assert subject() == "subject=CN=rotated"
        '';
    });
  };
}
