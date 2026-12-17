# Two local instances and a third on another machine: an application submits all
# along while they restart by turns and while one is killed with mail in
# its queue, and mail for the application waits while it is down.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    gatewayId = "eeeeeeeeeeee";
    billingId = "aaaaaaaaaaaa";
    python = pkgsLinux.python3.withPackages (p: [p.aiosmtpd]);
    sink = "${python}/bin/python3 ${./sink.py}";
    # One message a second, each on a connection of its own, until stopped.
    submit = pkgsLinux.writers.writeNu "submit" ''
      for i in 1..1000 {
        let sent = (do { ^${lib.getExe pkgsLinux.swaks} -6 --silent 2 --server ${gatewayId}.mesh --port 25 --from invoices@example.com --to $"n($i)@customer.example" --body hello } | complete)
        print (if $sent.exit_code == 0 { $"sent ($i)" } else { $"failed ($i)" })
        sleep 1sec
      }
    '';
  in {
    checks.kumomta-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = {
        exec = "printf %s ${meshFixture.psk}";
        secrets = {};
      };
      gateway = name: {
        imports = [top.self.modules.service.kumomta];
        idr.network.links.physical.publish = lib.mkIf (name == "mail") [
          {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            port = 25;
          }
        ];
        idr.mesh = {
          id = gatewayId;
          rolling = {
            enable = true;
            drainSeconds = 5;
          };
        };
        idr.dataDirs.default.path = "/data/${name}";
        idr.kumomta = {
          hostname = "mx.example.com";
          spool.flush = true;
          capture = {
            mode = "copy";
            meshId = "dddddddddddd";
            inherit psk;
          };
          clients.billing = {
            meshId = billingId;
            inherit psk;
            senders = ["example.com"];
            receive = {
              domains = ["billing.example.com"];
              port = 2525;
            };
          };
          queues.queue.default = {
            retry_interval = "5s";
            max_retry_interval = "5s";
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "kumomta-replicas";

      defaults = {
        environment.systemPackages = [pkgsLinux.swaks top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.idr-kumomta];
        networking.firewall.filterForward = true;
      };

      nodes = {
        alpha = {
          networking.firewall.trustedInterfaces = ["eth1"];
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              listen-address = "192.168.1.1";
              bind-dynamic = true;
              no-resolv = true;
              host-record = ["mx.customer.example,192.168.1.1"];
              mx-host = ["customer.example,mx.customer.example,10"];
            };
          };
          systemd.services.mx = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${sink} --host 192.168.1.1 --port 25 --store /var/lib/mx --mode /run/mx.mode";
          };
        };

        gamma = {
          specialisation.disabled.configuration.system.services.mail.idr.kumomta = {
            capture = lib.mkForce null;
            policy = ''
              kumo.on('spool_message_enumerated', function(msg)
                msg:set_meta('queue', 'customer.example')
              end)
            '';
          };
          idr.network.dns.nameservers = ["192.168.1.1"];
          system.services.mail = {
            imports = [(gateway "mail")];
            idr.kumomta.capture.mode = lib.mkForce "local";
          };
          specialisation.copy.configuration.system.services.mail.idr.kumomta.capture.mode = lib.mkOverride 40 "copy";
        };

        beta = {config, ...}: {
          idr.network.dns.nameservers = ["192.168.1.1"];
          system.services = {
            inbox = {
              imports = [config.system.services.mail.idr.kumomta.capture.module];
              idr.mailpit.retention = {
                maxAge = null;
                maxMessages = null;
              };
            };
            mail = gateway "mail";
            mail-2 = gateway "mail-2";
            billing = {
              imports = [top.self.modules.service.mesh config.system.services.mail.idr.kumomta.clients.billing.module];
              idr.mesh.id = billingId;
              process.argv = ["${python}/bin/python3" "${./sink.py}" "--port" "2525" "--store" "/var/lib/billing/mail"];
              systemd.service = {
                wantedBy = lib.mkOverride 900 [];
                serviceConfig = {
                  DynamicUser = true;
                  StateDirectory = "billing";
                };
              };
            };
          };
          # A setting that kumod applies as it starts.
          specialisation.logs.configuration.system.services = lib.genAttrs ["mail" "mail-2"] (_: {
            idr.kumomta.logs.max_segment_duration = "1 minute";
          });
        };
      };

      testScript =
        meshFixture.script
        + ''
          import json, re, time

          gateways = ["mail", "mail-2"]

          def main_pid(unit):
              return beta.succeed(f"systemctl show --property=MainPID --value {unit}.service").strip()

          def submissions():
              out = beta.succeed("journalctl --unit=submitter --output=cat")
              return re.findall(r"^sent (\d+)$", out, re.M), re.findall(r"^failed (\d+)$", out, re.M)

          def delivered():
              out = alpha.succeed("cat /var/lib/mx/*.json 2>/dev/null | jq -r '.to[]' || true")
              return set(out.split())

          def queued(unit):
              return beta.succeed(f"idr-kumomta {unit} queue-summary")

          # A declared but stopped gateway already consumes one place
          # in the restart budget. The third machine joins later.
          alpha.start()
          beta.start()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.wait_for_unit("mx.service")
          alpha.wait_for_unit("dnsmasq.service")
          for service in gateways + ["billing"]:
              beta.succeed(f"systemctl start --no-block {service}.service")
          for service in gateways + ["billing"]:
              beta.wait_for_unit(f"{service}.service")
              wait_registered(beta, service)
          beta.wait_until_succeeds(inside("jq -e '.instances | length == 2' /run/idr-mesh/peers/${gatewayId}.json", "billing"), timeout=90)
          beta.succeed(
              "systemd-run --unit=submitter --property=Type=exec "
              + "${lib.getExe' pkgsLinux.util-linux "nsenter"} --target $(systemctl show --property=MainPID --value billing.service) --mount --net ${submit}"
          )

          names = [json.loads(beta.succeed(f"cat /data/{unit}/instance-name.json"))["state"] for unit in gateways]
          assert len(set(names)) == 2, names

          with subtest("the instances restart by turns, and every submission succeeds"):
              before = {unit: main_pid(unit) for unit in gateways}
              beta.wait_until_succeeds("journalctl --unit=submitter --output=cat | grep -q '^sent 5$'", timeout=60)
              beta.succeed("/run/booted-system/specialisation/logs/bin/switch-to-configuration test", timeout=240)
              after = {unit: main_pid(unit) for unit in gateways}
              assert all(before[unit] != after[unit] for unit in gateways), (before, after)
              sent, failed = submissions()
              assert not failed, failed

          with subtest("a killed instance keeps its queue, while the other takes mail"):
              alpha.succeed("echo defer > /run/mx.mode")
              count = len(submissions()[0])
              beta.wait_until_succeeds(f"test $(journalctl --unit=submitter --output=cat | grep -c '^sent') -ge {count + 4}", timeout=30)
              holding = None
              deadline = time.time() + 30
              while holding is None and time.time() < deadline:
                  holding = next((unit for unit in gateways if "customer.example" in queued(unit)), None)
                  time.sleep(1)
              assert holding, "no instance holds mail"
              pid = main_pid(holding)
              beta.succeed(f"systemctl kill --signal=KILL {holding}.service")
              beta.wait_until_succeeds(f'p=$(systemctl show --property=MainPID --value {holding}.service); test "$p" -gt 0 && test "$p" != {pid}', timeout=60)
              beta.wait_until_succeeds(f"idr-kumomta {holding} queue-summary | grep -q customer.example", timeout=60)
              alpha.succeed("echo accept > /run/mx.mode")
              beta.succeed("systemctl stop submitter.service")
              sent, failed = submissions()
              assert not failed, failed
              expected = {f"n{i}@customer.example" for i in sent}
              alpha.wait_until_succeeds(
                  "test $(cat /var/lib/mx/*.json | jq -r '.to[]' | grep -c '^n[0-9]*@customer.example$') -ge " + str(len(expected)),
                  timeout=90,
              )
              assert expected <= delivered(), expected - delivered()

          with subtest("mail for a client waits while it is down"):
              beta.succeed("systemctl stop billing.service")
              status, out = alpha.execute("swaks --server 192.168.1.2 --port 25 --from a@internet.example --to support@billing.example.com 2>&1")
              assert status == 0, out
              gamma.start()
              time.sleep(10)
              beta.succeed("systemctl start billing.service")
              beta.wait_until_succeeds("grep -l support@billing.example.com /var/lib/private/billing/mail/*.json", timeout=90)

          inbox = inside("curl -fsS http://[::1]:8025/api/v1/messages?limit=1000", "inbox")
          beta.wait_until_succeeds(inbox + " | grep -q support@billing.example.com", timeout=90)

          with subtest("a local gateway shares the inbox and still delivers over the mesh"):
              gamma.succeed("systemctl start mail.service")
              wait_registered(gamma, "mail")
              name = json.loads(gamma.succeed("cat /data/mail/instance-name.json"))["state"]
              assert name not in names, (name, names)
              beta.wait_until_succeeds(inside("jq -e '.instances | length == 3' /run/idr-mesh/peers/${gatewayId}.json", "billing"), timeout=90)
              alpha.succeed("swaks --server 192.168.1.3 --from a@internet.example --to new@billing.example.com")
              beta.wait_until_succeeds("grep -l new@billing.example.com /var/lib/private/billing/mail/*.json", timeout=60)
              beta.wait_until_succeeds(inbox + " | grep -q new@billing.example.com", timeout=90)
              gamma.fail(inside("getent hosts mx.customer.example", "mail"))
              gamma.fail(inside("ip route get 192.168.1.1", "mail"))
              hidden = [f"hidden{i}@customer.example" for i in range(101)]
              send = "swaks -6 --server ::1 --from a@example.com --to "
              gamma.succeed(inside(send + "local@customer.example," + ",".join(hidden)
                                  + " --header 'To: local@customer.example' --attach /etc/hosts", "mail"))
              beta.wait_until_succeeds(inbox + " | grep -q local@customer.example", timeout=60)
              messages = json.loads(beta.succeed(inbox))["messages"]
              copies = [m for m in messages if any(a["Address"] == "local@customer.example" for a in m["To"])]
              assert len(copies) == 1 and copies[0]["Attachments"] == 1, copies
              assert {a["Address"] for a in copies[0]["Bcc"]} == set(hidden), copies

          with subtest("enabling delivery never sends local mail out of the spool"):
              gamma.succeed("/run/booted-system/specialisation/copy/bin/switch-to-configuration test")
              gamma.wait_until_succeeds(inside(send + "copy@customer.example", "mail"))
              alpha.wait_until_succeeds("grep -l copy@customer.example /var/lib/mx/*.json", timeout=60)
              beta.wait_until_succeeds(inbox + " | grep -q copy@customer.example", timeout=60)
              assert not delivered().intersection(hidden + ["local@customer.example"])

          with subtest("disabling capture leaves undelivered copies on their own queue"):
              beta.succeed("systemctl stop inbox")
              gamma.succeed(inside(send + "pending@customer.example", "mail"))
              alpha.wait_until_succeeds("grep -l pending@customer.example /var/lib/mx/*.json", timeout=60)
              gamma.succeed("/run/booted-system/specialisation/disabled/bin/switch-to-configuration test")
              gamma.wait_until_succeeds("idr-kumomta mail queue-summary | grep idr-capture", timeout=60)
              gamma.succeed(inside(send + "ordinary@customer.example", "mail"))
              alpha.wait_until_succeeds("grep -l ordinary@customer.example /var/lib/mx/*.json", timeout=60)
              alpha.succeed("test $(grep -l pending@customer.example /var/lib/mx/*.json | wc -l) -eq 1")
        '';
    });
  };
}
