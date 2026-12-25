# One member that is no cluster, behind an ingress: a program outside the
# mesh uses the S3 API through the ingress, with paths that Envoy would
# otherwise rewrite, and people reach the console.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rustfs-standalone = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      storageId = "5f5f00000011";
      ingressId = "5f5f00000012";
      s3Domain = "status.example.test";
      consoleDomain = "vault.example.test";
      # Certificates of the Envoy checks, for test domains only.
      fixtures = ../../envoy/checks/fixtures;
      psk = {exec = "printf %s ${meshFixture.psk}";};
      value = text: {
        exec = "printf %s ${lib.escapeShellArg text}";
        secrets = {};
      };
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "rustfs-standalone";

      nodes.alpha = {
        config,
        pkgs,
        ...
      }: let
        nixos = config;
      in {
        virtualisation.memorySize = lib.mkForce 2048;
        environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-rustfs-cli pkgs.jq];
        networking.firewall.filterForward = true;
        # A deployment that changes no secret.
        specialisation.archive.configuration.system.services.storage.idr.rustfs.buckets.archive = {};
        specialisation.grant.configuration.system.services.storage.idr.rustfs = {
          # RustFS rejects this change. Its previous grant must not reach
          # the new key that names the policy.
          policies.download = lib.mkForce {};
          users = {
            writer.policies = lib.mkForce ["readonly"];
            temporary = {
              secretKey = value "public-test-temporary";
              policies = ["readwrite"];
            };
            unused = {
              secretKey = value "public-test-unused";
              policies = ["download"];
            };
          };
        };

        system.services.storage = {
          imports = [top.self.modules.service.rustfs];
          idr.mesh.id = storageId;
          idr.dataDirs.default.path = "/srv/storage";
          idr.rustfs = {
            accessKey = "public-test-root";
            secretKey = value "public-test-root-secret";
            console.enable = true;
            buckets.reports.configuration = {
              lifecycle.Rule = [
                {
                  ID = "expire";
                  Status = "Enabled";
                  Filter.Prefix = "";
                  Expiration.Days = 365;
                }
              ];
              publicAccessBlock.BlockPublicPolicy = true;
            };
            buckets.profiles.policy = {
              Version = "2012-10-17";
              Statement = [
                {
                  Effect = "Allow";
                  Principal = "*";
                  Action = ["s3:GetObject"];
                  Resource = ["arn:aws:s3:::profiles/*"];
                  # The network of the machines, not the mesh's of the
                  # gateway.
                  Condition.IpAddress."aws:SourceIp" = ["192.168.1.0/24"];
                }
              ];
            };
            policies.download = {
              Version = "2012-10-17";
              Statement = [
                {
                  Effect = "Allow";
                  Action = ["s3:GetObject"];
                  Resource = ["arn:aws:s3:::reports/*"];
                }
              ];
            };
            users.writer = {
              secretKey = value "public-test-writer";
              policies = ["readwrite"];
            };
            gateways.public = {
              s3 = [s3Domain];
              console = [consoleDomain];
            };
          };
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress.certificates = {
              tls-status = fixtures + "/status.enc.json";
              tls-vault = fixtures + "/vault-first.enc.json";
            };
          };
        };

        # The ingress role: one HTTPS listener with a filter chain per
        # certificate, which normalizes paths as the guide's ingress does.
        system.services.ingress = {config, ...}: let
          certificates = lib.filter (secret: secret ? tls_certificate) config.idr.envoy.resources.secrets;
        in {
          imports = [top.self.modules.service.envoy nixos.system.services.storage.idr.envoy.gateways.public.module];
          idr.network.links.physical.publish.https = {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            port = 443;
          };
          idr.mesh.id = ingressId;
          idr.envoy.httpRedirect.enable = false;
          idr.envoy.resources = {
            listeners = [
              {
                name = "https";
                address.socket_address = {
                  address = "::";
                  port_value = 443;
                  ipv4_compat = true;
                };
                listener_filters = [
                  {
                    name = "envoy.filters.listener.tls_inspector";
                    typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                  }
                ];
                filter_chain_matcher.matcher_tree = {
                  input = {
                    name = "server-name";
                    typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
                  };
                  custom_match = {
                    name = "domains";
                    typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                  };
                };
                filter_chains =
                  map (secret: {
                    inherit (secret) name;
                    transport_socket = {
                      name = "envoy.transport_sockets.tls";
                      typed_config = typed "transport_sockets.tls.v3.DownstreamTlsContext" // {common_tls_context.tls_certificate_sds_secret_configs = [{inherit (secret) name;}];};
                    };
                    filters = [
                      {
                        name = "envoy.filters.network.http_connection_manager";
                        typed_config =
                          typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                          // {
                            stat_prefix = "https";
                            use_remote_address = true;
                            normalize_path = true;
                            merge_slashes = true;
                            path_with_escaped_slashes_action = "UNESCAPE_AND_REDIRECT";
                            rds.route_config_name = "https";
                            http_filters = [
                              {
                                name = "envoy.filters.http.router";
                                typed_config = typed "filters.http.router.v3.Router";
                              }
                            ];
                          };
                      }
                    ];
                  })
                  certificates;
              }
            ];
            routes = [{name = "https";}];
          };
        };
      };

      testScript =
        meshFixture.script
        + ''
          start_all()
          for service in ["storage", "ingress"]:
              alpha.wait_for_unit(f"{service}.service", timeout=180)
          beta.succeed("cp ${fixtures}/ca.pem /tmp/ca.pem")

          # A request from outside the mesh through the ingress, signed as S3
          # expects when a user is given: (status, body).
          def https(domain, path, method="GET", user=None, data=None, host=None):
              signed = f"--aws-sigv4 aws:amz:us-east-1:s3 --user {user} " if user else ""
              body = (f"--data-binary '{data}' " if data is not None else "") + (f"--header 'Host: {host}' " if host else "")
              status = beta.succeed(
                  "curl --noproxy '*' --silent --show-error --max-time 20 --cacert /tmp/ca.pem "
                  + f"--resolve {domain}:443:192.168.1.1 --request {method} {signed}{body}"
                  + f"--output /tmp/body --write-out '%{{http_code}}' 'https://{domain}{path}'"
              )
              return int(status), beta.succeed("cat /tmp/body")

          writer = "writer:public-test-writer"

          with subtest("one member serves the declared bucket to the declared user through the ingress"):
              # RustFS keeps a key that it was asked for too early unknown for
              # up to a minute, so the first request waits for the key.
              alpha.wait_until_succeeds("idr-rustfs-cli storage rc admin user info rustfs writer --json | jq -e '.policies == [\"readwrite\"]'", timeout=90)
              def stored(_):
                  return https("${s3Domain}", "/reports/plain.txt", "PUT", writer, "plain")[0] == 200
              retry(stored, timeout_seconds=60)
              assert https("${s3Domain}", "/reports/plain.txt", user=writer) == (200, "plain")
              assert https("${s3Domain}", "/reports/plain.txt")[0] == 403
              rules = json.loads(alpha.succeed("idr-rustfs-cli storage rc bucket lifecycle rule list rustfs/reports --json"))["rules"]
              assert [(rule["id"], rule["expiration"]["days"]) for rule in rules] == [("expire", 365)], rules
              assert "idr_rustfs_access_refused 0" in alpha.succeed("cat /run/storage-control/control.prom")

          with subtest("a path reaches RustFS as the client sent it"):
              # Anyone in the machines' network reads the bucket, as its
              # declared policy says, so RustFS learns the client's address;
              # and its name only begins like a path that stays in the mesh. Envoy
              # would otherwise redirect a path with an escaped slash and
              # merge a doubled one, which RustFS refuses.
              alpha.succeed("echo odd | idr-rustfs-cli storage rc pipe rustfs/profiles/odd/key.txt")
              assert https("${s3Domain}", "/profiles/odd%2Fkey.txt") == (200, "odd\n")
              assert https("${s3Domain}", "/profiles/odd//key.txt")[0] == 400

          with subtest("the S3 domain keeps the members' own interfaces to the mesh, and the console's domain serves the console"):
              for path in ["/rustfs/admin/v3/list-users", "/health", "/rustfs/rpc/read", "/node_service.NodeService/Ping"]:
                  assert https("${s3Domain}", path)[0] == 404, path
              status, page = https("${consoleDomain}", "/rustfs/console/index.html")
              assert status == 200 and "<html" in page.lower(), (status, page[:200])
              assert https("${consoleDomain}", "/rustfs/admin/v3/list-users")[0] in (401, 403)
              assert https("${consoleDomain}", "/rustfs/rpc/read")[0] == 404
              # A connection for one of the domains leads to no other host's
              # routes, where its path would arrive as it was sent.
              assert https("${s3Domain}", "/rustfs/%72pc/read", host="${consoleDomain}")[0] == 421
              assert https("${consoleDomain}", "/profiles/odd/key.txt", host="${s3Domain}")[0] == 421

          with subtest("once everything is as declared, the member asks RustFS only for the pools' use, once a minute"):
              def requests():
                  return float(alpha.succeed("grep '^idr_rustfs_control_requests_total ' /run/storage-control/control.prom").split()[1])
              def idle(_):
                  sent = requests()
                  alpha.succeed("sleep 20")
                  return requests() - sent <= 1
              retry(idle, timeout_seconds=90)

          with subtest("a deployment that only declares another bucket leads to it, and RustFS runs on"):
              running = alpha.succeed("systemctl show storage.service --property=MainPID --value")
              alpha.succeed("/run/booted-system/specialisation/archive/bin/switch-to-configuration test", timeout=300)
              alpha.wait_until_succeeds("idr-rustfs-cli storage rc bucket list rustfs | grep -F archive", timeout=60)
              assert alpha.succeed("systemctl show storage.service --property=MainPID --value") == running

          with subtest("rollback restores the writer and revokes a key even if the last pass never recorded success"):
              alpha.succeed("/run/booted-system/specialisation/grant/bin/switch-to-configuration test", timeout=300)
              applied = f"{scope}${storageId}/shared/rustfs-applied"
              record = admin + f"get {applied} --print-value-only"
              alpha.wait_until_succeeds(record + """ | jq -e '(.users.temporary | length) > 0 and .users.unused == "" and .policies.download == ""'""", timeout=90)
              temporary = "temporary:public-test-temporary"
              assert https("${s3Domain}", "/reports/plain.txt", user="unused:public-test-unused")[0] == 403
              assert https("${s3Domain}", "/reports/plain.txt", user=temporary) == (200, "plain")
              assert https("${s3Domain}", "/reports/new.txt", "PUT", writer, "new")[0] == 403

              # Leave the actual writes in place and restore the mesh record
              # from just before the controller reported their success.
              alpha.succeed("systemctl stop storage-control.service")
              revision = json.loads(alpha.succeed(admin + f"get {applied} --write-out=json"))["kvs"][0]["mod_revision"]
              pending = json.loads(alpha.succeed(record + f" --rev={int(revision) - 1}"))
              assert pending["digest"] == "" and pending["users"] == {"writer": "", "temporary": "", "unused": ""}, pending
              alpha.succeed(admin + f"put {applied} '{json.dumps(pending)}'")
              alpha.succeed("/run/booted-system/bin/switch-to-configuration test", "systemctl start storage-control.service", timeout=300)
              alpha.wait_until_succeeds(record + """ | jq -e '.digest != "" and (.users | keys) == ["writer"]'""", timeout=90)
              assert https("${s3Domain}", "/reports/plain.txt", user=temporary)[0] == 403
              assert https("${s3Domain}", "/reports/new.txt", "PUT", writer, "new")[0] == 200
              assert alpha.succeed("systemctl show storage.service --property=MainPID --value") == running

          with subtest("the objects outlast a restart"):
              alpha.succeed("systemctl restart storage.service")
              alpha.wait_for_unit("storage.service", timeout=120)
              def served(_):
                  return https("${s3Domain}", "/reports/plain.txt", user=writer) == (200, "plain")
              retry(served, timeout_seconds=60)
        '';
    });
  };
}
