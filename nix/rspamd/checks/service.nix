top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rspamd = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      inherit (pkgs) pkgsLinux;
      scanId = "d05000000003";
      mailId = "d05000000004";
      psk.exec = "printf %s ${meshFixture.psk}";
      client = nodes.beta.system.services.mail.idr.rspamd-client.mail;
      localClient = nodes.beta.system.services.local-app.idr.rspamd-client.local;
      gateway = nodes.alpha.system.services.app.idr.kumomta-client.sender;
      # Rspamd expands the variable and the template, except in a secret.
      literal = "$DBDIR{{1}}";
      printed = value: "printf %s ${lib.escapeShellArg value}";
      policy = map: {
        "multimap.conf".idr_policy = {
          type = "header";
          header = "X-IDR-Policy";
          glob = true;
          inherit map;
          symbol = "IDR_POLICY";
          score = 100.0;
        };
      };
      rules = pkgs.writeText "rspamd.local.lua" ''
        local rspamd_ip = require 'rspamd_ip'
        local submitter = rspamd_ip.from_string('${meshFixture.prefix}:2222:2222:2222::')

        -- Requires what only the SMTP session of the submitting service gives.
        rspamd_config.IDR_ENVELOPE = {
          callback = function(task)
            local ip = task:get_from_ip()
            local from = task:get_from('smtp') or {}
            local recipients = task:get_recipients('smtp') or {}
            return ip and ip:is_valid() and ip:apply_mask(96) == submitter
              and task:get_helo() == 'client.example.test'
              and #from == 1 and from[1].addr == 'sender@example.test'
              and #recipients == 1 and recipients[1].addr == 'listed@example.test'
          end,
          score = 8.0,
        }

        rspamd_config.IDR_STALL = {
          callback = function(task)
            if task:get_header('X-IDR-Stall') then
              task:add_timer(60, function() end)
            end
          end,
          score = 0.0,
        }
      '';
    in {
      name = "rspamd";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];

      defaults = {config, ...}: {
        virtualisation.memorySize = lib.mkForce 2048;
        idr.secrets.policy.exec = lib.mkDefault (printed "blocked${literal}");
        system.services.scan = {
          imports = [top.self.modules.service.rspamd];
          idr.dataDirs.default.path = "/data/scan";
          idr.mesh = {
            id = scanId;
            rolling.enable = true;
            # A peer without a grant to scan.
            peers.${meshFixture.instances.beta.id} = {inherit psk;};
          };
          idr.rspamd = {
            clients.mail = {
              meshId = mailId;
              inherit psk;
            };
            local = policy [config.idr.secrets.policy];
            files."rspamd.local.lua" = rules;
          };
        };
      };

      nodes.alpha = {config, ...}: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        idr.secrets.controller.exec = printed "controller-password";
        system.services = {
          app.imports = [nodes.beta.system.services.mail.idr.kumomta.clients.sender.module];
          scan.idr = {
            rspamd.local."worker-controller.inc" = {
              bind_socket = "*:11334";
              password = config.idr.secrets.controller;
            };
            mesh.peers.${meshFixture.instances.beta.id}.inbound.controller = {
              proto = "tcp";
              port = 11334;
            };
          };
        };
      };

      nodes.beta = {
        # One service gets a new secret and the other a new setting.
        specialisation.updated.configuration = {
          idr.secrets.policy.exec = printed "refused${literal}";
          system.services.local-scan.idr.rspamd.local."multimap.conf".idr_policy.map = lib.mkForce ["refused"];
        };
        idr.network.namespaces.local-mail = {};
        system.services = {
          app.idr.mesh.peers.${scanId} = {inherit psk;};
          mail = {
            imports = [
              top.self.modules.service.kumomta
              nodes.alpha.system.services.scan.idr.rspamd.clients.mail.kumomtaModule
            ];
            idr.dataDirs.default.path = "/data/mail";
            idr.mesh.id = mailId;
            # Accepted mail stays in the queue for the sender's own domain.
            idr.network.links.physical.routes = {
              smtp.enable = false;
              mta-sts.enable = false;
            };
            idr.kumomta = {
              hostname = "mx.example.test";
              clients.sender = {
                meshId = meshFixture.instances.alpha.id;
                inherit psk;
                senders = ["example.test"];
                receive = {
                  domains = ["example.test"];
                  port = 2525;
                };
              };
            };
          };
          local-scan = {
            imports = [top.self.modules.service.rspamd];
            idr.dataDirs.default.path = "/data/local-scan";
            idr.network.join = "local-mail";
            idr.rspamd = {
              clients.local = {};
              local = policy ["blocked"];
            };
          };
          local-app = {
            imports = [nodes.beta.system.services.local-scan.idr.rspamd.clients.local.module];
            idr.network.join = "local-mail";
            process.argv = [(lib.getExe' pkgsLinux.coreutils "sleep") "infinity"];
            systemd.service.serviceConfig.DynamicUser = true;
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        import shlex

        blocked = "blocked${literal}"
        refused = "refused${literal}"
        curl = "curl --noproxy '*' -fsS --connect-timeout 3 --max-time 15 "

        def scan(value, url, service="mail"):
            message = "\n".join([
                "From: Sender <sender@example.test>",
                "To: Inbox <inbox@example.test>",
                "Subject: Policy check",
                "Date: Mon, 05 Jan 2026 10:00:00 +0000",
                "Message-ID: <policy-check@example.test>",
                "MIME-Version: 1.0",
                "Content-Type: text/plain; charset=utf-8",
                f"X-IDR-Policy: {value}",
                "",
                "Hello from the private test network.",
                "",
            ])
            return inside(curl + f"--data-binary {shlex.quote(message)} {shlex.quote(url)}", service)

        def expect(value, matched, url, service="mail"):
            check = (
                '.symbols.IDR_POLICY and .action == "reject"' if matched
                else '(.symbols | has("IDR_POLICY") | not) and .action != "reject"'
            )
            beta.wait_until_succeeds(scan(value, url, service) + f" | jq -e '{check}'", timeout=60)

        def scanned(machine):
            metrics = machine.succeed(inside(curl + "http://127.0.0.1:11334/metrics", "scan"))
            return next(float(line.split()[1]) for line in metrics.splitlines() if line.startswith("rspamd_scanned_total "))

        def wait_replicas(count):
            beta.wait_until_succeeds(
                inside("getent ahostsv6 ${client.host}", "mail")
                + f" | awk '{{print $1}}' | sort -u | wc -l | grep -x {count}",
                timeout=60,
            )

        def submit(value, *options):
            return inside(
                "${lib.getExe' pkgsLinux.swaks "swaks"} -6 --server ${gateway.host} --port ${toString gateway.port} "
                "--from sender@example.test --to inbox@example.test --header 'Subject: Policy check' "
                f"--header 'X-IDR-Policy: {value}' --body 'Hello from the private test network.' {shlex.join(options)} 2>&1"
            )

        def rejected(response, value, *options):
            return f"({submit(value, *options)} || true) | grep -E '^<[*][*] +{response}[ -]'"

        def spam_headers(*options):
            accepted = alpha.succeed(submit("ordinary", "--add-header", "X-Spam: No", *options))
            queued = accepted.split(" ids=")[1].split()[0]
            url = f"http://[::1]:8000/api/admin/inspect-message/v1?id={queued}&want_body=true"
            message = json.loads(beta.succeed(inside(curl + shlex.quote(url), "mail")))["message"]["data"]
            return [line for line in message.splitlines() if line.lower().startswith("x-spam")]

        with subtest("both replicas apply the local rule and count their scans"):
            setup_mesh()
            beta.wait_for_unit("mail.service")
            addresses = []
            for machine in members.values():
                machine.wait_for_unit("scan.service")
                link = json.loads(machine.succeed(inside("ip -j -6 addr show dev idr-mesh", "scan")))
                addresses.append(link[0]["addr_info"][0]["local"])
            urls = [f"http://[{address}]:${toString client.port}/checkv2" for address in addresses]
            for machine, url in zip(members.values(), urls):
                expect("ordinary", False, url)
                before = scanned(machine)
                expect(blocked, True, url)
                assert scanned(machine) > before
            wait_replicas(2)
            expect(blocked, True, "${client.url}")

        with subtest("only granted peers scan or reach an open controller, which asks for the password"):
            beta.wait_until_succeeds(inside("getent ahostsv6 ${client.host}"), timeout=30)
            for address, url in zip(addresses, urls):
                beta.fail(scan("ordinary", url, "app"))
                beta.fail(inside(curl + f"http://[{address}]:11334/metrics", "mail"))
            controller = f"http://[{addresses[0]}]:11334/metrics"
            beta.succeed(inside(curl + f"-H 'Password: controller-password' {controller}"))
            beta.fail(inside(curl + controller))

        with subtest("a scanner without a mesh ID serves its own namespace"):
            beta.wait_for_unit("local-scan.service")
            beta.wait_for_unit("local-app.service")
            beta.fail("test -e /run/idr-mesh-agent/registered/local-scan")
            expect("ordinary", False, "${localClient.url}", "local-app")
            expect("blocked", True, "${localClient.url}", "local-app")

        with subtest("KumoMTA accepts and rejects mail by the scanner's verdict"):
            alpha.wait_until_succeeds(submit("ordinary"), timeout=90)
            alpha.succeed(rejected("550 5.7.1", blocked))

        with subtest("the scanner gets the SMTP session, and its verdict replaces the sender's"):
            assert spam_headers() == []
            assert spam_headers("--helo", "client.example.test", "--to", "listed@example.test") == ["X-Spam: Yes"]

        with subtest("mail without a complete scan or a readable header is not accepted"):
            alpha.succeed(rejected("451 4.7.1 try again", "ordinary", "--add-header", "X-IDR-Stall: yes"))
            alpha.succeed(rejected("550 5.6.0", "ordinary", "--add-header", "\ufeffX-Spam: No"))

        with subtest("a changed secret and a changed rule apply without a restart"):
            processes = "systemctl show scan.service local-scan.service -p InvocationID -p MainPID"
            running = beta.succeed(processes)
            beta.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=90)
            expect(refused, True, urls[1])
            expect(blocked, False, urls[1])
            expect("refused", True, "${localClient.url}", "local-app")
            expect("blocked", False, "${localClient.url}", "local-app")
            assert beta.succeed(processes) == running

        with subtest("mail continues with the remaining replica"):
            alpha.succeed("systemctl stop scan.service")
            wait_replicas(1)
            alpha.wait_until_succeeds(rejected("550 5.7.1", refused), timeout=60)
            alpha.wait_until_succeeds(submit(blocked), timeout=60)

        with subtest("mail is deferred while no scanner runs"):
            beta.succeed("systemctl stop scan.service")
            alpha.wait_until_succeeds(rejected("451 4.7.1", "ordinary"), timeout=60)
      '';
    });
  };
}
