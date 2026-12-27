# A cluster as the README's: alpha and beta form it with a quorum queue, and
# the orders application on alpha publishes through the mesh. Deployments then
# exercise the cluster's lifecycle:
#
# - streams: with beta lost, deployments finish on alpha, which waits for its
#   quorum, and on gamma, a fresh member that waits for a serving one. Both
#   are active and unready, and can restart or stop. Once beta returns, alpha
#   recovers and gamma joins. The quorum queue and an existing stream gain
#   replicas on gamma. Both use all three;
# - rotate: a member restarts during a staggered cookie rotation;
# - roll: a changed setting restarts the members one at a time, which rejoin
#   with the new cookie, while no message that the broker confirmed is lost;
#   the stream, whose leader moves, replicates still.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.rabbitmq-cluster = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      brokerId = "4b1c0d2e9f10";
      ordersId = "7d3e5a1b2c40";
      secret = key: {
        sopsFile = ./fixtures/secrets.enc.json;
        inherit key;
      };
      examples = import ./examples.nix {inherit secret ordersId;};
      client = pkgs.writers.writePython3 "rabbitmq-test-client" {
        libraries = [pkgs.python3Packages.pika];
        flakeIgnore = ["E501"];
      } (builtins.readFile ./client.py);
      stages = ["streams" "rotate" "roll"];
      member = {
        config,
        pkgs,
        ...
      }: let
        stage = config.rabbitmqTest.stage;
      in {
        options.rabbitmqTest.stage = lib.mkOption {
          type = lib.types.ints.between 0 3;
          default = 0;
          description = "The deployment: none, or one of the stages, in order.";
        };

        config = {
          virtualisation.memorySize = lib.mkForce 2048;
          environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-rabbitmq];

          system.services.rabbitmq = {
            imports = [top.self.modules.service.rabbitmq examples.broker (examples.cluster brokerId)];
            idr.mesh.id = brokerId;
            idr.dataDirs.default.path = "/p1/rabbitmq";
            idr.rabbitmq = {
              plugins = ["rabbitmq_stream"];
              definitions.queues = [
                {
                  vhost = "orders";
                  name = "orders.stream";
                  durable = true;
                  arguments."x-queue-type" = "stream";
                }
              ];
              previousCookie = lib.mkIf (stage >= 2) (secret "cookie");
              cookie = lib.mkIf (stage >= 2) (lib.mkForce (secret "cookie-2"));
              settings."log.console.level" = lib.mkIf (stage >= 3) "warning";
            };
            # Start each VM on demand after etcd takes its registration.
            systemd.service.wantedBy = lib.mkIf (stage == 0) (lib.mkOverride 900 []);
          };

          specialisation = lib.listToAttrs (lib.imap1 (index: name: lib.nameValuePair name {configuration.rabbitmqTest.stage = index;}) stages);
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "rabbitmq-cluster";

      nodes = {
        alpha = {config, ...}: let
          nixos = config;
        in {
          imports = [member];
          system.services.orders = {
            imports = [
              top.self.modules.service.mesh
              examples.application
              nixos.system.services.rabbitmq.idr.rabbitmq.clients.orders.module
            ];
            idr.mesh.id = ordersId;
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
        };
        beta.imports = [member];
        gamma = {
          imports = [member];
          idr.mesh.publicAddresses = ["192.168.1.3"];
          idr.mesh.etcd.main = {
            username = "mesh-gamma";
            password = {
              sopsFile = ../../mesh/checks/fixtures/etcd-passwords.enc.json;
              key = "mesh-alpha";
            };
          };
        };
      };

      testScript = ''
        ${meshFixture.script}

        import ipaddress

        brokers = [alpha, beta, gamma]
        amqp = "/run/credentials/orders.service/amqp-url"

        def app(*arguments):
            return inside(" ".join(["${client}", *arguments]), "orders")

        def listed(machine, *arguments):
            return json.loads(machine.succeed(" ".join(["idr-rabbitmq rabbitmq", *arguments, "--formatter json"])))

        def pid(machine):
            return machine.succeed("systemctl show rabbitmq.service --property=MainPID --value").strip()

        def identity(machine):
            return json.loads(machine.succeed("cat /p1/rabbitmq/instance-name.json"))["state"]

        def running(machine):
            return sorted(listed(machine, "rabbitmqctl cluster_status")["running_nodes"])

        # Waits until the stream's every replica has the message at an offset.
        def replicated(offset, count=3):
            alpha.wait_until_succeeds(
                "idr-rabbitmq rabbitmq rabbitmq-streams stream_status orders.stream --vhost orders --formatter json"
                f" | jq -e 'length == {count} and all(.committed_offset == {offset})'",
                timeout=60,
            )

        health = "/run/idr-mesh-readiness/rabbitmq/status.json"

        # The broker serves and its definitions are applied.
        def await_serving(machine, timeout=180):
            machine.wait_until_succeeds(
                f"jq -e .ready {health} && test $(systemctl show rabbitmq-definitions -P SubState) = exited", timeout=timeout
            )

        # Both units have started, while the broker takes no traffic.
        def assert_waiting(machine):
            machine.succeed("test $(systemctl show rabbitmq -P SubState) = running")
            machine.wait_until_succeeds("test $(systemctl show rabbitmq-definitions -P SubState) = running", timeout=60)
            machine.wait_until_succeeds(f"jq -e '.ready == false' {health}", timeout=30)

        # Deploy a stage to the selected machines together.
        def deploy(stage, machines=brokers):
            for machine in machines:
                machine.succeed(
                    f"systemd-run --no-block --unit=deploy-{stage} --property=Type=oneshot --property=RemainAfterExit=yes "
                    f"{system[machine]}/specialisation/{stage}/bin/switch-to-configuration test"
                )
            for machine in machines:
                machine.wait_until_succeeds(f"test $(systemctl show deploy-{stage}.service --property=ActiveState --value) != activating", timeout=600)
                machine.succeed(f"systemctl is-active deploy-{stage}.service")
            for machine in machines:
                await_serving(machine)

        # A machine registers when it boots. Start gamma later, so that it
        # cannot become the founder.
        for machine in [alpha, beta]:
            machine.start()
        system = {machine: machine.succeed("readlink -f /run/current-system").strip() for machine in [alpha, beta]}
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        for machine in [alpha, beta]:
            machine.succeed("systemctl start --no-block rabbitmq.service")
        alpha.succeed("systemctl start --no-block orders.service")
        for machine in [alpha, beta]:
            await_serving(machine, timeout=300)

        with subtest("Two members form a cluster with a quorum queue"):
            names = {machine: identity(machine) for machine in [alpha, beta]}
            assert len(set(names.values())) == 2
            assert running(alpha) == sorted("rabbit@" + name for name in names.values())
            bootstrap = scope + "${brokerId}/shared/rabbitmq-bootstrap"
            record = json.loads(alpha.succeed(f"{admin} get {bootstrap} -w json"))["kvs"][0]
            assert not record.get("lease")
            assert json.loads(alpha.succeed(f"{admin} get {bootstrap} --print-value-only")) in names.values()
            alpha.succeed(
                "idr-rabbitmq rabbitmq rabbitmqctl list_queues -p orders name members --formatter json"
                " | jq -e '.[] | select(.name == \"orders.jobs\") | .members | length == 2'"
            )
            alpha.wait_until_succeeds(app("publish", amqp, "orders.jobs", "first"), timeout=90)
            alpha.succeed(app("publish", amqp, "orders.stream", "before"))
            replicated(0, 2)

        def deploy_waiting(machine):
            machine.succeed(f"{system[machine]}/specialisation/streams/bin/switch-to-configuration test", timeout=120)
            assert_waiting(machine)
            machine.succeed("systemctl reload rabbitmq.service")

        with subtest("Deployments finish while members wait for a quorum or a serving peer"):
            alpha.succeed("systemctl stop rabbitmq.service")
            beta.succeed("sync")
            beta.crash()
            # Until its registration expires, a deployment on alpha would wait
            # for readiness as beside a ready member, and gamma could select it.
            alpha.wait_until_succeeds(
                "jq -e 'any(.state.peers[]; .serviceId == \"${brokerId}\" and (.registrationPresent | not))' /run/idr-mesh-agent/peers/rabbitmq.json", timeout=60
            )
            deploy_waiting(alpha)
            waiting = pid(alpha)
            alpha.succeed("systemctl restart rabbitmq.service", timeout=180)
            assert pid(alpha) != waiting
            assert_waiting(alpha)
            waiting = pid(alpha)
            gamma.start()
            gamma.wait_for_unit("multi-user.target", timeout=120)
            system[gamma] = gamma.succeed("readlink -f /run/current-system").strip()
            deploy_waiting(gamma)
            gamma.succeed("systemctl stop rabbitmq.service", timeout=120)
            gamma.succeed("test $(systemctl show rabbitmq -P ActiveState) = inactive")
            gamma.succeed("systemctl start rabbitmq.service", timeout=120)
            assert_waiting(gamma)

        with subtest("The lost member returns, alpha recovers, and the fresh member joins with replicas"):
            beta.start()
            beta.succeed("systemctl start --no-block rabbitmq.service")
            for machine in brokers:
                await_serving(machine)
            assert pid(alpha) == waiting
            assert {machine: identity(machine) for machine in [alpha, beta]} == names
            names[gamma] = identity(gamma)
            assert len(set(names.values())) == 3
            nodes = sorted("rabbit@" + name for name in names.values())
            for machine in brokers:
                assert running(machine) == nodes, running(machine)
            alpha.wait_until_succeeds(
                "idr-rabbitmq rabbitmq rabbitmqctl list_queues -p orders name members --formatter json"
                " | jq -e '.[] | select(.name == \"orders.jobs\") | .members | length == 3'",
                timeout=90,
            )
            # A member that was absent at startup is now in the hosts file.
            # Stream clients resolve its persistent name to the current address.
            hosts_file = "/run/idr-mesh/peers/${brokerId}.hosts"
            hosts = alpha.succeed(inside(f"cat {hosts_file}", "rabbitmq"))
            addresses = {name: ipaddress.IPv6Address(address) for address, name in (line.split() for line in hosts.splitlines())}
            assert addresses[names[alpha]].is_loopback and set(addresses) == set(names.values()), hosts
            advertised = gamma.succeed("idr-rabbitmq rabbitmq rabbitmqctl eval 'binary_to_list(rabbit_stream:host()).'")
            endpoint = json.loads(advertised)
            assert endpoint == f"{names[gamma]}.${brokerId}.mesh"
            alpha.wait_until_succeeds(inside(f"getent ahostsv6 {endpoint}", "rabbitmq") + f" | grep -F '{addresses[names[gamma]]}'", timeout=30)
            replicated(0)
            deploy("streams")

        with subtest("A new cookie applies by reloads"):
            before = {machine: pid(machine) for machine in brokers}

            def cookie(machine):
                return machine.succeed("idr-rabbitmq rabbitmq rabbitmqctl eval 'rabbit_nodes:cookie_hash().'").strip()

            original = cookie(alpha)
            deploy("rotate", [alpha])
            assert cookie(alpha) == original and pid(alpha) == before[alpha]
            alpha.succeed("systemctl restart rabbitmq.service")
            await_serving(alpha)
            assert cookie(alpha) == original and len(running(alpha)) == 3
            before[alpha] = pid(alpha)
            deploy("rotate", [gamma, beta])
            changed = cookie(alpha)
            assert changed != original
            for machine in brokers:
                assert pid(machine) == before[machine], machine.name
                assert cookie(machine) == changed
                assert running(machine) == nodes, running(machine)

        with subtest("A changed setting restarts the members one at a time, and no confirmed message is lost"):
            # In the workload's private /tmp, which it may write.
            publisher = inside(f"${client} publish-loop {amqp} orders.jobs /tmp/publisher-stop /tmp/publisher.log", "orders")
            alpha.succeed(f"cat > /run/publisher.sh <<'EOF'\n{publisher}\nEOF")
            alpha.succeed("systemd-run --unit=publisher bash /run/publisher.sh")
            alpha.wait_until_succeeds(inside("test -s /tmp/publisher.log", "orders"), timeout=60)
            before = {machine: pid(machine) for machine in brokers}
            deploy("roll")
            for machine in brokers:
                assert pid(machine) != before[machine], machine.name
                assert cookie(machine) == changed
                assert running(machine) == nodes, running(machine)
            # When each member left the state active and entered it again, in microseconds.
            turns = sorted(
                [
                    int(machine.succeed(f"date -d \"$(systemctl show rabbitmq -P {edge}Timestamp --timestamp=us+utc)\" +%s%6N"))
                    for edge in ("ActiveExit", "ActiveEnter")
                ]
                for machine in brokers
            )
            assert all(first[1] < second[0] for first, second in zip(turns, turns[1:])), turns
            alpha.succeed(inside("touch /tmp/publisher-stop", "orders"))
            alpha.wait_until_fails("systemctl is-active publisher.service", timeout=30)
            print(alpha.succeed(app("drain", amqp, "orders.jobs", "/tmp/publisher.log")))
            alpha.succeed(app("publish", amqp, "orders.stream", "after"))
            replicated(1)

        with subtest("Stopping a member keeps it in the cluster until the operator retires it"):
            gamma.succeed("systemctl stop rabbitmq.service")
            removed = "rabbit@" + names[gamma]
            assert removed in listed(alpha, "rabbitmqctl cluster_status")["disk_nodes"]
            alpha.succeed(f"idr-rabbitmq rabbitmq rabbitmqctl forget_cluster_node {removed}")
            assert removed not in listed(alpha, "rabbitmqctl cluster_status")["disk_nodes"]
      '';
    });
  };
}
