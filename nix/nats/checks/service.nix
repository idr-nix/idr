top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.nats = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      secret = value: {exec = "printf %s ${lib.escapeShellArg value}";};
      psk = secret meshFixture.psk;
      manager = "public-test-manager";
      applications = {
        checkout = "ac0000000002";
        shipping = "ac0000000003";
      };
      client = name: publish: {
        meshId = applications.${name};
        inherit psk;
        account = "ORDERS";
        users.${name} = {
          password = secret "public-test-${name}";
          permissions = {
            inherit publish;
            subscribe = ["_INBOX.${name}.>"];
          };
        };
      };
      broker = generation: {config, ...}: {
        imports = [top.self.modules.service.nats];
        idr.mesh.id = "ac0000000001";
        idr.dataDirs.default.path = "/srv/events";
        idr.secrets.manager = secret manager;
        idr.nats = {
          cluster = {
            enable = true;
            inherit psk;
          };
          settings = {
            jetstream = true;
            accounts.ORDERS = {
              jetstream = true;
              users = [
                {
                  user = "manager";
                  password = config.idr.secrets.manager;
                }
              ];
            };
          };
          clients = {
            checkout = client "checkout" ["orders.created"];
            shipping = client "shipping" [
              "$JS.API.CONSUMER.INFO.ORDERS.shipping"
              "$JS.API.CONSUMER.MSG.NEXT.ORDERS.shipping"
              "$JS.ACK.ORDERS.shipping.>"
              "$JS.ACK.*.*.ORDERS.shipping.>"
            ];
          };
          provisionInterval = 5;
          provision.orders = {
            user = "manager";
            password = config.idr.secrets.manager;
            streams.ORDERS = {
              mode = "reconcile";
              settings =
                {
                  subjects = ["orders.created"];
                  storage = "file";
                  num_replicas = 3;
                  discard = "new";
                  description =
                    if generation == "initial"
                    then "new"
                    else "updated";
                }
                // lib.optionalAttrs (generation == "unsafe") {max_msgs = 1;};
            };
            consumers = lib.optionalAttrs (generation == "initial") {
              ORDERS.shipping.settings = {
                ack_policy = "explicit";
                ack_wait = 2000000000;
                num_replicas = 3;
              };
            };
          };
        };
      };
      deploy = generation: {
        configuration.system.services = {
          events = lib.mkForce (broker generation);
          local-events.idr.secrets.editor.sopsFile = lib.mkForce ../../testing/fixtures/runtime-secrets/promoted.enc.json;
        };
      };
      editor = nodes.alpha.system.services.local-events.idr.nats.clients.editor;
      prepared = (top.idr-lib.rotatingLogin editor.rotation editor.users.editor.password).next;
      endpoints = lib.mapAttrs (name: _: lib.getAttrs ["host" "port" "user"] nodes.gamma.system.services.${name}.idr.nats-client.${name}) applications;
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "nats";
      defaults.system.services.events = broker "initial";
      nodes.alpha = machine: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        idr.network.namespaces.local-events = {};
        system.services.local-events = {config, ...}: {
          imports = [top.self.modules.service.nats];
          idr.network.join = "local-events";
          idr.secrets.editor = {
            sopsFile = ../../testing/fixtures/runtime-secrets/generated.enc.json;
            format = "json";
            key = "password";
            generate.password = {};
          };
          idr.nats.clients.editor = {
            rotation.names = ["editor" "editor-b" "editor-c"];
            users.editor = {
              password = config.idr.secrets.editor;
              permissions.publish = ["local.events"];
            };
          };
        };
        system.services.editor = {config, ...}: let
          credentials = config.idr.nats-client.editor.credentials;
          load = "${pkgs.pkgsLinux.coreutils}/bin/cp --remove-destination ${credentials.path} /run/editor/login";
        in {
          imports = [machine.config.system.services.local-events.idr.nats.clients.editor.module];
          idr.network.join = "local-events";
          idr.nats-client.editor.onChange = "reload";
          process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "editor";
            RuntimeDirectoryMode = "0700";
            ExecStartPre = [load];
            ExecReload = [load];
          };
        };
        specialisation = {
          update = deploy "update";
          unsafe = deploy "unsafe";
        };
      };
      nodes.gamma.system.services =
        lib.mapAttrs (name: id: {config, ...}: {
          imports = [nodes.alpha.system.services.events.idr.nats.clients.${name}.module];
          idr.mesh.id = id;
          process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            LoadCredential = "password:${config.idr.nats-client.${name}.password.path}";
          };
        })
        applications;

      testScript = ''
        ${meshFixture.script}

        cli = "${pkgs.pkgsLinux.natscli}/bin/nats --no-context --timeout 4s"
        endpoints = json.loads('${builtins.toJSON endpoints}')

        def application(name, args):
            endpoint = endpoints[name]
            password = gamma.succeed(inside(f"cat /run/credentials/{name}.service/password", name)).strip()
            return inside(f"{cli} --server nats://{endpoint['host']}:{endpoint['port']} "
                          f"--user {endpoint['user']} --password {password} --inbox-prefix _INBOX.{name} {args}", name)

        def manage(args):
            return inside(f"{cli} --server nats://127.0.0.1:4222 --user manager --password ${manager} {args}", "events")

        def core(login):
            return inside(f"{cli} --server nats://127.0.0.1:4222 --user {login['user']} --password {login['password']} "
                          "pub -q local.events edit", "editor")

        def monitor(path):
            return inside(f"curl -fsS --max-time 3 http://127.0.0.1:8222/{path}", "events")

        def servers(count):
            alpha.wait_until_succeeds(monitor("jsz") + f" | jq -e '.meta_cluster | .leader and .cluster_size == {count}'", timeout=90)

        def server_name(machine):
            return machine.succeed(monitor("varz") + " | jq -er .server_name").strip()

        def switch(generation):
            alpha.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=90)

        stream = manage("stream info ORDERS -j")
        consumer = manage("consumer info ORDERS shipping -j")
        replicated = " | jq -e '.cluster | .leader and (.replicas | length == 2 and all(.current))'"

        with subtest("a third copy of the role joins and makes a three-replica stream possible"):
            alpha.start()
            beta.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            servers(2)
            gamma.start()
            servers(3)
            for app in endpoints:
                gamma.wait_for_unit(f"{app}.service")
            alpha.wait_until_succeeds(stream + replicated, timeout=90)
            alpha.wait_until_succeeds(consumer + replicated, timeout=60)
            brokers = {server_name(machine): machine for machine in members.values()}
            assert len(brokers) == 3

        with subtest("checkout publishes only to its subject and shipping leaves an order pending"):
            for order in (1, 2):
                publish = application("checkout", f"req --raw -H Nats-Msg-Id:{order} orders.created order-{order}")
                gamma.wait_until_succeeds(publish + f""" | jq -e '.stream == "ORDERS" and .seq == {order}'""", timeout=45)
            gamma.succeed(application("checkout", "req --raw orders.cancelled forbidden") + " 2>&1 | grep -i 'permissions violation'")
            pull = application("shipping", "consumer next ORDERS shipping --raw --wait 4s")
            assert gamma.succeed(pull + " --ack").strip() == "order-1"
            assert gamma.succeed(pull + " --no-ack").strip() == "order-2"
            alpha.wait_until_succeeds(consumer + " | jq -e '.ack_floor.stream_seq == 1 and .num_ack_pending == 1'")
            alpha.wait_until_succeeds(inside("curl -fsS http://127.0.0.1:7777/metrics", "events")
                + " | grep -E '^gnatsd_varz_jetstream_meta_cluster_size.* 3$'", timeout=45)

        with subtest("leader loss redelivers only the pending order and the previous leader returns"):
            old = json.loads(alpha.succeed(stream))["cluster"]["leader"]
            leader = brokers[old]
            survivor = beta if leader is alpha else alpha
            leader.succeed("systemctl kill --kill-whom=main --signal=STOP events")
            try:
                survivor.wait_until_succeeds(stream + f""" | jq -e '.cluster.leader | . and . != "{old}"'""", timeout=45)
                gamma.wait_until_succeeds(pull + " --ack | grep -Fx order-2", timeout=45)
                survivor.wait_until_succeeds(consumer + " | jq -e '.ack_floor.stream_seq == 2 and .num_ack_pending == 0'")
            finally:
                leader.succeed("systemctl kill --kill-whom=main --signal=KILL events")
            leader.wait_until_succeeds(monitor("healthz"), timeout=45)
            assert server_name(leader) == old
            alpha.wait_until_succeeds(stream + replicated, timeout=60)
            alpha.wait_until_succeeds(consumer + replicated, timeout=60)

        with subtest("Core accepts a prepared login before the editor reloads it and retains the old login"):
            alpha.wait_for_unit("editor.service")
            loaded = inside("cat /run/editor/login", "editor")
            initial = json.loads(alpha.succeed(loaded))
            promoted = {"user": "editor-b", "password": alpha.succeed("cat ${prepared.path}").strip()}
            assert initial["user"] == "editor" and initial["password"] != promoted["password"]
            alpha.succeed(core(initial), core(promoted))
            alpha.succeed(manage("stream add RETURNS --subjects=returns.created --defaults"))
            alpha.succeed(manage("pub -J returns.created kept"))
            invocation = "systemctl show events local-events editor -P InvocationID"
            before = alpha.succeed(invocation)
            switch("update")
            alpha.wait_until_succeeds(loaded + """ | jq -e '.user == "editor-b"'""", timeout=45)
            assert json.loads(alpha.succeed(loaded)) == promoted
            alpha.succeed(core(promoted), core(initial))
            alpha.wait_until_succeeds(stream + """ | jq -e '.config.description == "updated"'""", timeout=60)
            assert alpha.succeed(invocation) == before
            alpha.succeed(consumer + " | jq -e '.ack_floor.stream_seq == 2'")

        with subtest("drift in a stream limit preserves data, application streams and consumer progress"):
            switch("unsafe")
            alpha.wait_until_succeeds("journalctl -u events-provision --no-pager | grep 'JetStream configuration drift.*max_msgs'", timeout=60)
            alpha.succeed(stream + " | jq -e '.config.max_msgs == -1 and .state.messages == 2'")
            alpha.succeed(consumer + " | jq -e '.ack_floor.stream_seq == 2'")
            alpha.succeed(manage("stream get RETURNS 1 -j") + """ | jq -e '(.data | @base64d) == "kept"'""")

        with subtest("expiry removes only the outgoing login without a deployment"):
            alpha.wait_for_unit("idr-secrets-expire.service")
            deadline = json.loads(alpha.succeed("cat /run/idr-secrets-expiry.json"))["state"]
            alpha.succeed(core(initial), f"date -s @{deadline // 10**9 + 2}")
            assert "Authorization Violation" in alpha.wait_until_fails(core(initial) + " 2>&1", timeout=45)
            alpha.succeed(core(promoted))
            assert "Authorization Violation" in alpha.fail(core({**initial, "password": promoted["password"]}) + " 2>&1")
            assert alpha.succeed(invocation) == before
      '';
    });
  };
}
