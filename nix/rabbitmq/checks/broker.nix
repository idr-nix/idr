# One broker, as the README's first example, and its application on the same
# machine: only what is declared exists; the application connects through
# the mesh with the password that the client module gives it, also over TLS
# with a certificate of the mesh; a durable message survives a restart; a
# deployment that changes a password, removes a user and adds a policy keeps
# the broker running. A person on beta publishes through alpha's ingress,
# with AMQP over TLS and an access token whose group grants it.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rabbitmq-broker = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      brokerId = "4b1c0d2e9f10";
      ordersId = "7d3e5a1b2c40";
      gatewayId = "9e9e9e9e9e9e";
      psk = {exec = "printf %s ${meshFixture.psk}";};
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      # The identity provider's signing key, which protects only test data.
      keys = pkgs.runCommand "rabbitmq-test-signing" {nativeBuildInputs = [pkgs.openssl];} ''
        mkdir $out
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $out/private.pem 2>/dev/null
        openssl pkey -in $out/private.pem -pubout -out $out/public.pem
        chmod 0644 $out/private.pem
      '';
      secret = key: {
        sopsFile = ./fixtures/secrets.enc.json;
        inherit key;
      };
      examples = import ./examples.nix {inherit secret ordersId;};
      client = pkgs.writers.writePython3 "rabbitmq-test-client" {
        libraries = [pkgs.python3Packages.pika];
        flakeIgnore = ["E501"];
      } (builtins.readFile ./client.py);
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "rabbitmq-broker";

      nodes.alpha = {
        config,
        pkgs,
        ...
      }: let
        nixos = config;
      in {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        options.rabbitmqTest.changed = lib.mkEnableOption "the later deployment";

        config = {
          virtualisation.memorySize = lib.mkForce 2048;
          environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-rabbitmq];

          system.services.rabbitmq = {
            imports = [top.self.modules.service.rabbitmq examples.broker (examples.tls brokerId)];
            idr.mesh.id = brokerId;
            idr.dataDirs.default.path = "/p1/rabbitmq";
            idr.rabbitmq = {
              settings.cluster_name = secret "cluster-name";
              # A user that is no client, without tags.
              definitions.users = lib.mkIf (!config.rabbitmqTest.changed) [
                {
                  name = "audit";
                  password = secret "audit-password";
                }
              ];
              definitions.policies = lib.mkIf config.rabbitmqTest.changed [
                {
                  vhost = "orders";
                  name = "jobs";
                  pattern = "^orders\\.jobs$";
                  apply-to = "queues";
                  definition.delivery-limit = 5;
                }
              ];
              # An operator policy, a limit over the applications' own.
              definitions.parameters = lib.mkIf config.rabbitmqTest.changed [
                {
                  vhost = "orders";
                  component = "operator_policy";
                  name = "limits";
                  value = {
                    pattern = ".*";
                    apply-to = "queues";
                    priority = 0;
                    definition.max-length-bytes = 104857600;
                  };
                }
              ];
              clients.orders = {
                otherPasswords.orders-next = secret "orders-password-2";
                activeUser = lib.mkIf config.rabbitmqTest.changed "orders-next";
              };
              # People with access tokens, whose group mq-writers grants
              # the vhost orders, through the ingress.
              plugins = ["rabbitmq_auth_backend_oauth2" "rabbitmq_prometheus"];
              settings = {
                "auth_backends.1" = "rabbit_auth_backend_internal";
                "auth_backends.2" = "rabbit_auth_backend_oauth2";
                "auth_oauth2.resource_server_id" = "rabbitmq";
                "auth_oauth2.default_key" = "test";
                "auth_oauth2.signing_keys.test" = "${keys}/public.pem";
                "auth_oauth2.additional_scopes_key" = "groups";
                "auth_oauth2.scope_aliases.mq-writers" = "rabbitmq.read:orders/* rabbitmq.write:orders/* rabbitmq.configure:orders/*";
              };
              gateways.public.amqp = true;
            };
            idr.envoy.gateways.public = {
              id = gatewayId;
              inherit psk;
              ingress.certificates.tls-mq = ./fixtures/mq.enc.json;
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };

          # The ingress.
          networking.firewall.filterForward = true;
          system.services.gateway = {
            imports = [top.self.modules.service.envoy nixos.system.services.rabbitmq.idr.envoy.gateways.public.module];
            idr.network.links.physical.publish.amqps = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 5671;
            };
            idr.mesh = {
              id = gatewayId;
            };
            idr.envoy.resources.listeners = [
              {
                name = "amqps";
                address.socket_address = {
                  address = "::";
                  port_value = 5671;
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
              }
            ];
          };

          system.services.orders = {config, ...}: let
            amqp = config.idr.rabbitmq-client.orders;
          in {
            imports = [
              top.self.modules.service.mesh
              examples.application
              nixos.system.services.rabbitmq.idr.rabbitmq.clients.orders.module
            ];
            idr.mesh.id = ordersId;
            # Exercise the login of an application on the other generation.
            idr.secrets.other-url = let
              next = !nixos.rabbitmqTest.changed;
              user =
                if next
                then "orders-next"
                else "orders";
            in {
              secrets.PASSWORD = secret (
                if next
                then "orders-password-2"
                else "orders-password"
              );
              template = "amqp://${user}:$PASSWORD@${amqp.host}:${toString amqp.port}/orders";
            };
            idr.secrets.amqps-url = {
              secrets.PASSWORD = amqp.password;
              template = "amqps://${amqp.user}:$PASSWORD@${amqp.host}:${toString amqp.tlsPort}/orders";
            };
            idr.secrets-restarts = [config.idr.secrets.amqps-url.restartTarget config.idr.secrets.other-url.restartTarget];
            systemd.service.serviceConfig.LoadCredential = ["amqps-url:${config.idr.secrets.amqps-url.path}" "other-url:${config.idr.secrets.other-url.path}"];
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };

          specialisation.invalid.configuration = {
            system.services.rabbitmq.idr.rabbitmq.definitions = {
              users = [
                {
                  name = "partial";
                  password = secret "audit-password";
                }
              ];
              permissions = [
                {
                  user = "absent";
                  vhost = "orders";
                  read = ".*";
                  write = "^$";
                  configure = "^$";
                }
              ];
            };
          };
          specialisation.changed.configuration.rabbitmqTest.changed = true;
        };
      };

      # The person, outside the mesh.
      nodes.beta = {
        networking.extraHosts = "192.168.1.1 mq.example.test";
        security.pki.certificateFiles = [./fixtures/ca.pem];
        environment.systemPackages = [pkgs.step-cli];
      };

      testScript = ''
        ${meshFixture.script}
        from datetime import timedelta

        amqp = "/run/credentials/orders.service/amqp-url"
        amqps = "/run/credentials/orders.service/amqps-url"
        other = "/run/credentials/orders.service/other-url"

        def app(*arguments):
            return inside(" ".join(["${client}", *arguments]), "orders")

        def listed(*arguments):
            return json.loads(alpha.succeed(" ".join(["idr-rabbitmq rabbitmq", *arguments, "--formatter json"])))

        def users():
            return {user["user"] for user in listed("rabbitmqctl list_users")}

        def pid():
            return alpha.succeed("systemctl show rabbitmq.service --property=MainPID --value").strip()

        alpha.start()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        alpha.succeed("systemctl start rabbitmq.service orders.service")
        alpha.wait_for_unit("rabbitmq-definitions.service")
        wait_registered(alpha, "rabbitmq")
        wait_registered(alpha, "orders")

        with subtest("the local collector scrapes the broker"):
            alpha.wait_for_unit("telemetry-collector.service")
            address = "${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.rabbitmq.metrics.rabbitmq.address}"
            expected = set(${builtins.toJSON (import ./alert-tests.nix).metrics})

            def exposes_alert_metrics(last_try):
                status, scrape = alpha.execute(inside(f"curl -fsS --max-time 5 http://{address}/metrics", "telemetry-collector"))
                missing = expected - {line.partition(" ")[0].partition("{")[0] for line in scrape.splitlines()}
                complete = status == 0 and not missing
                assert complete or not last_try, f"scrape exited with status {status}, missing metrics: {missing}"
                return complete

            retry(exposes_alert_metrics, timeout=timedelta(seconds=60))

        with subtest("Only what is declared exists, and the data is in the data directory"):
            assert users() == {"orders", "orders-next", "audit"}, users()
            assert [vhost["name"] for vhost in listed("rabbitmqctl list_vhosts")] == ["orders"]
            name = json.loads(alpha.succeed("cat /p1/rabbitmq/instance-name.json"))["state"]
            alpha.succeed(f"test -d /p1/rabbitmq/data/rabbit@{name}")

        with subtest("The application connects through the mesh"):
            alpha.wait_until_succeeds(app("publish", amqp, "orders.jobs", "first"), timeout=60)

        with subtest("A durable message survives a restart, after which the definitions apply again"):
            applied = alpha.succeed("systemctl show rabbitmq-definitions.service --property=InvocationID --value").strip()
            alpha.succeed("systemctl restart rabbitmq.service")
            alpha.wait_until_succeeds(
                f"test $(systemctl show rabbitmq-definitions.service --property=InvocationID --value) != {applied}"
                " && systemctl is-active rabbitmq-definitions.service",
                timeout=120,
            )
            alpha.wait_until_succeeds(app("consume", amqp, "orders.jobs", "first"), timeout=60)

        with subtest("AMQPS with the mesh's certificate and a client that switches first"):
            alpha.succeed(app("publish", amqps, "orders.jobs", "tls"))
            alpha.succeed(app("consume", other, "orders.jobs", "tls"))

        with subtest("A person publishes through the ingress with an access token that the group grants"):
            beta.start()
            wait_registered(alpha, "gateway")

            def token(groups):
                now = int(alpha.succeed("date +%s"))
                payload = json.dumps({"groups": groups})
                return beta.succeed(f"echo '{payload}' | step crypto jwt sign --key ${keys}/private.pem --alg RS256 --kid test --iss https://auth.example.test --aud rabbitmq --sub alice --nbf {now - 60} --iat {now} --exp {now + 300}").strip()

            def person(groups, action, body):
                beta.succeed(f"echo amqps://alice:{token(groups)}@mq.example.test:5671/orders > /tmp/person-url")
                return f"${client} {action} /tmp/person-url orders.jobs {body}"

            beta.wait_until_succeeds(person(["mq-writers"], "publish", "person"), timeout=60)
            beta.succeed(person(["mq-writers"], "consume", "person"))
            beta.fail(person(["others"], "publish", "refused"))

        with subtest("A secret in the settings reaches RabbitMQ, and the feature flags are enabled"):
            assert listed("rabbitmqctl cluster_status")["cluster_name"] == "public-test-cluster"
            flags = listed("rabbitmqctl list_feature_flags name state stability")
            assert all(flag["state"] == "enabled" for flag in flags if flag["stability"] == "stable"), flags

        system = alpha.succeed("readlink -f /run/current-system").strip()
        running = pid()
        with subtest("A refused import records the user it created and leaves the broker serving"):
            alpha.fail(f"{system}/specialisation/invalid/bin/switch-to-configuration test")
            assert pid() == running and "partial" in users()
            alpha.succeed(app("publish", amqp, "orders.jobs", "during"))
            alpha.succeed(app("consume", amqp, "orders.jobs", "during"))

        with subtest("A corrected deployment removes the partial user and switches logins with both still usable"):
            alpha.succeed(f"{system}/specialisation/changed/bin/switch-to-configuration test")
            assert pid() == running
            assert users() == {"orders", "orders-next"}, users()
            assert [policy["name"] for policy in listed("rabbitmqctl list_policies -p orders")] == ["jobs"]
            assert [policy["name"] for policy in listed("rabbitmqctl list_operator_policies -p orders")] == ["limits"]
            alpha.wait_until_succeeds(app("publish", amqp, "orders.jobs", "second"), timeout=60)
            alpha.succeed(app("consume", other, "orders.jobs", "second"))
      '';
    });
  };
}
