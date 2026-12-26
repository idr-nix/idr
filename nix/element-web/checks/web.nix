# A browser opens the served release, finds the configured homeserver and
# frames Element Call. A deployment then changes both configurations while the
# browser keeps its cache.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    package = top.self.packages.${guest.stdenv.hostPlatform.system}.element-web;
    site = "http://localhost:8080";
    settings = server: {
      # Equal lengths, so that only the content tells the configurations apart.
      default_server_name = "${server}.test";
      disable_custom_urls = true;
      element_call.use_exclusively = true;
    };
    # Without these, the browser would use Element's public integration manager.
    served = settings:
      builtins.toJSON (settings
        // {
          integrations_ui_url = null;
          integrations_rest_url = null;
        });
    call = mode: {matrix_rtc_mode = mode;};
    direct = {
      default_server_config."m.homeserver".base_url = "https://matrix.direct.test";
      disable_custom_urls = true;
    };
    certificate = guest.runCommand "element-web-homeserver" {nativeBuildInputs = [guest.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=homeserver -keyout $out/key.pem -out $out/cert.pem
    '';
    browse =
      guest.writers.writePython3Bin "browse" {
        libraries = [guest.python3Packages.selenium];
        flakeIgnore = ["E501"];
      } ''
        import json
        import sys
        from selenium import webdriver
        from selenium.webdriver.common.by import By
        from selenium.webdriver.support.ui import WebDriverWait

        options = webdriver.ChromeOptions()
        options.binary_location = "${lib.getExe guest.chromium}"
        for argument in [
            "--headless=new",
            "--user-data-dir=/var/lib/browser/profile",
            # Every other host is the stand-in homeserver.
            "--host-resolver-rules=MAP * [::1], EXCLUDE localhost",
            "--ignore-certificate-errors",
        ]:
            options.add_argument(argument)
        service = webdriver.ChromeService("${lib.getExe guest.chromedriver}")

        requests = """
          return performance.getEntriesByType('resource')
            .map(({name, responseStatus}) => [name, responseStatus])
        """
        frame = """
          const frame = document.createElement('iframe');
          frame.id = 'call';
          frame.src = 'widgets/element-call/index.html';
          document.body.append(frame);
        """


        def config_status(driver):
            loaded = dict(driver.execute_script(requests))
            return loaded.get(f"{sys.argv[1]}/widgets/element-call/config.json")


        def rendered(driver):
            return driver.execute_script(
                "return document.getElementById('root')?.childElementCount"
            )


        with webdriver.Chrome(options, service) as driver:
            wait = WebDriverWait(driver, 60)
            driver.get(f"{sys.argv[1]}/#/login")
            picker = (By.CSS_SELECTOR, ".mx_ServerPicker_server")
            server = wait.until(lambda d: d.find_element(*picker).text)
            loaded = driver.execute_script(requests)
            driver.execute_script(frame)
            driver.switch_to.frame("call")
            status = wait.until(config_status)
            wait.until(rendered)
            # As Element Call asks, so an answer can come from the cache.
            call = driver.execute_script(
                "return fetch('config.json').then(reply => reply.json())"
            )
            driver.get("http://localhost:8082/")
            driver.switch_to.frame(0)
            foreign = driver.execute_script("return location.href")
            json.dump({
                "server": server,
                "loaded": loaded,
                "call": [status, call],
                "foreign": foreign,
            }, sys.stdout)
      '';
  in {
    checks.element-web = pkgs.testers.runNixOSTest {
      name = "element-web";
      nodes.machine = {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh];
        _module.args.inputs = top.inputs;
        virtualisation = {
          memorySize = 3072;
          cores = 4;
        };
        environment.systemPackages = [browse];
        users.groups.browser = {};
        users.users.browser = {
          isSystemUser = true;
          group = "browser";
          home = "/var/lib/browser";
          createHome = true;
        };
        system.services = {
          element = {
            imports = [top.self.modules.service.element-web];
            idr.element-web = {
              settings = settings "alpha";
              callSettings = call "matrix_2_0";
            };
            idr.nginx.settings.http.server.element.listen = "[::]:8080";
          };
          other = {
            imports = [top.self.modules.service.element-web];
            idr.element-web.settings = direct;
            idr.nginx.settings.http.server.element.listen = "[::]:8081";
          };
          homeserver = {
            imports = [top.self.modules.service.nginx];
            idr.nginx.settings.http.server = {
              matrix = {
                listen = "[::1]:443 ssl";
                ssl_certificate = "${certificate}/cert.pem";
                ssl_certificate_key = "${certificate}/key.pem";
                default_type = "application/json";
                add_header = "Access-Control-Allow-Origin * always";
                location = {
                  "= /.well-known/matrix/client".return = ''200 '{"m.homeserver":{"base_url":"https://matrix.$host"}}' '';
                  "= /_matrix/client/versions".return = ''200 '{"versions":["v1.1","v1.13"]}' '';
                  "= /_matrix/client/v3/login".return = ''200 '{"flows":[{"type":"m.login.password"}]}' '';
                  "/".return = ''404 '{"errcode":"M_UNRECOGNIZED"}' '';
                };
              };
              foreign = {
                listen = "[::1]:8082";
                default_type = "text/html";
                location."/".return = ''200 '<iframe src="${site}/widgets/element-call/index.html"></iframe>' '';
              };
            };
          };
        };
        specialisation.updated.configuration.system.services.element.idr.element-web = {
          settings.default_server_name = lib.mkForce "gamma.test";
          callSettings.matrix_rtc_mode = lib.mkForce "compatibility";
        };
      };

      testScript = ''
        import json
        from datetime import timedelta

        site = "${site}"
        other = "http://localhost:8081"
        call_config = "/widgets/element-call/config.json"

        def head(path, options=""):
            status, *lines = machine.succeed(f"curl -sS -o /dev/null -D - {options} {site}{path}").splitlines()
            headers = {name.lower(): value.strip() for name, _, value in (line.partition(":") for line in lines)}
            return int(status.split()[1]), headers

        def config(path, base=site):
            return json.loads(machine.succeed(f"curl -fsS {base}{path}"))

        def browse(base=site):
            page = json.loads(machine.succeed(f"runuser -u browser -- env HOME=/var/lib/browser browse {base}", timeout=timedelta(minutes=3)))
            hosts = {url.split("/")[2] for url, _ in page["loaded"]}
            return page, hosts

        def master(service):
            return machine.succeed(f"systemctl show {service} -p MainPID --value").strip()

        def workers(service):
            pid = master(service)
            return machine.succeed(f"cat /proc/{pid}/task/{pid}/children").split()

        for service in ["element", "other", "homeserver"]:
            machine.wait_for_unit(f"{service}.service")
        machine.wait_until_succeeds(f"curl -fsS -o /dev/null {site}/ {other}/", timeout=timedelta(seconds=30))

        with subtest("the release is served with exactly the configured settings"):
            assert machine.succeed(f"curl -fsS {site}/version").strip() == "v${package.version}"
            machine.succeed(f"curl -fsS {site}/ | cmp - ${package}/index.html")
            assert config("/config.json") == json.loads('${served (settings "alpha")}')
            assert config(call_config) == json.loads('${builtins.toJSON (call "matrix_2_0")}')
            assert config("/config.json", other) == json.loads('${served direct}')

        with subtest("every kind of response has its type, caching and security headers"):
            script, = machine.succeed("cd ${package} && ls bundles/*/bundle.js").split()
            wasm = machine.succeed("cd ${package} && ls *.wasm").split()[0]
            translation = machine.succeed("cd ${package} && ls i18n/en_EN.*.json").strip()
            fixed = "public, max-age=31536000, immutable"
            for path, status, kind, cache in [
                ("/", 200, "text/html", "no-cache"),
                ("/config.json", 200, "application/json", "no-cache"),
                (call_config, 200, "application/json", "no-cache"),
                ("/widgets/element-call/index.html", 200, "text/html", "no-cache"),
                (f"/{translation}", 200, "application/json", "no-cache"),
                ("/sw.js", 200, "application/javascript", "no-cache"),
                (f"/{script}", 200, "application/javascript", fixed),
                (f"/{wasm}", 200, "application/wasm", fixed),
                # The page asks for its host's configuration first.
                ("/config.localhost.json", 404, "text/html", None),
            ]:
                found, headers = head(path)
                assert found == status, (path, found)
                assert headers["content-type"] == kind, (path, headers)
                assert headers.get("cache-control") == cache, (path, headers)
                assert headers["x-frame-options"] == "SAMEORIGIN", (path, headers)
                assert headers["x-content-type-options"] == "nosniff", (path, headers)
                assert "frame-ancestors 'self'" in headers["content-security-policy"], (path, headers)

        with subtest("the browser finds only the configured homeserver and frames Element Call"):
            page, hosts = browse()
            assert page["server"] == "alpha.test", page
            assert hosts == {"localhost:8080", "alpha.test", "matrix.alpha.test"}, hosts
            assert page["call"] == [200, {"matrix_rtc_mode": "matrix_2_0"}], page
            # Another origin gets an error page in its frame.
            assert page["foreign"].startswith("chrome-error:"), page
            page, hosts = browse(other)
            assert page["server"] == "matrix.direct.test", page
            assert hosts == {"localhost:8081", "matrix.direct.test"}, hosts

        with subtest("a deployment replaces both configurations without a failed request"):
            tags = {path: head(path)[1]["etag"] for path in ["/config.json", call_config]}
            for path, tag in tags.items():
                assert head(path, f"-H 'If-None-Match: {tag}'")[0] == 304, path
            before = {service: (master(service), workers(service)) for service in ["element", "other"]}
            machine.succeed(
                "systemd-run --unit=visitor sh -c "
                f"'while ${lib.getExe guest.curl} -fsS --max-time 5 -o /dev/null {site}/ -o /dev/null {site}/config.json; do :; done'"
            )
            machine.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=timedelta(minutes=2))
            retry(lambda _: config("/config.json")["default_server_name"] == "gamma.test", timeout=timedelta(seconds=30))
            retry(lambda _: not set(workers("element")) & set(before["element"][1]), timeout=timedelta(seconds=30))
            machine.succeed("systemctl is-active visitor.service", "systemctl stop visitor.service")
            assert master("element") == before["element"][0]
            assert (master("other"), workers("other")) == before["other"]
            assert config("/config.json") == json.loads('${served (settings "gamma")}')
            assert config(call_config) == json.loads('${builtins.toJSON (call "compatibility")}')

        with subtest("a browser with the old configuration in its cache takes the new one"):
            for path, tag in tags.items():
                assert head(path, f"-H 'If-None-Match: {tag}'")[0] == 200, path
            page, hosts = browse()
            assert page["server"] == "gamma.test", page
            assert page["call"] == [200, {"matrix_rtc_mode": "compatibility"}], page
            assert hosts == {"localhost:8080", "gamma.test", "matrix.gamma.test"}, hosts
      '';
    };
  };
}
