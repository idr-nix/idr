top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # A renewal of gamma's certificate, from another CA so that the served
    # certificate tells the two apart.
    renewed = pkgs.runCommand "etcd-rbac-renewed-certificate" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=etcd-gamma.example.test -addext subjectAltName=DNS:etcd-gamma.example.test \
        -keyout $out/key.pem -out $out/cert.pem
    '';
  in {
    checks.etcd-rbac = pkgs.testers.runNixOSTest ({nodes, ...}: {
      imports = [(lib.modules.importApply ./auth-fixture.nix {inherit top;})];
      name = "etcd-rbac";
      nodes.alpha = {
        config,
        pkgs,
        ...
      }: let
        # Of the configuration that takes effect, which can replace a secret.
        updatedRBAC = config: {
          endpoints = map (name: {domain = "etcd-${name}.example.test";}) ["alpha" "beta" "gamma"];
          caCert = ./fixtures/ca.pem;
          rootPassword = config.idr.secrets.root-password;
          roles.audit.permissions = [{target = "/status";}];
          roles.application.permissions = [
            {
              target = "/application/";
              prefix = true;
            }
          ];
          users.application = {
            password = config.idr.secrets.application-password;
            roles = ["application"];
          };
        };
      in {
        # The test starts it, to observe the cluster without authentication.
        systemd.services.idr-etcd-rbac-main.wantedBy = lib.mkForce [];
        # Generation switching registers its closure in the guest store.
        virtualisation.writableStore = true;
        idr.network.physical.enable = true;
        # A new root password, as a secret reference.
        systemd.tmpfiles.rules = [
          "d /run/etcd-rbac-test 0750 root root -"
          "C /run/etcd-rbac-test/root-password 0440 root root - ${pkgs.writeText "root-password" "public-test-root-rotated"}"
        ];
        systemd.targets.etcd-rbac-test-secrets = {};
        idr.etcd.clusters.main.rbac = {
          roles.monitor.permissions = [
            {target = "/status";}
            # A range without an end.
            {target.from = "/tail/";}
          ];
          users.monitor = {
            password = config.idr.secrets.application-password;
            roles = ["monitor"];
          };
        };
        specialisation = {
          permissions.configuration = {config, ...}: {
            idr.etcd.clusters.main.rbac = lib.mkForce (updatedRBAC config);
          };
          password.configuration = {config, ...}: {
            idr.etcd.clusters.main.rbac = lib.mkForce (updatedRBAC config);
            idr.secrets.application-password.sopsFile = lib.mkForce ./fixtures/updated.enc.json;
          };
          previous.configuration = {config, ...}: {
            idr.etcd.clusters.main.rbac = lib.mkForce (updatedRBAC config);
            idr.secrets.application-password.sopsFile = lib.mkForce ./fixtures/updated.enc.json;
            # Another value of the same file, as the new root password.
            idr.secrets.root-password.key = "application-password";
          };
          root.configuration = {config, ...}: {
            idr.etcd.clusters.main.rbac = lib.mkForce (updatedRBAC config
              // {
                rootPassword = {
                  path = "/run/etcd-rbac-test/root-password";
                  group = "root";
                  reloadTarget = "etcd-rbac-test-secrets.target";
                  restartTarget = "etcd-rbac-test-secrets.target";
                };
              });
            idr.secrets.application-password.sopsFile = lib.mkForce ./fixtures/updated.enc.json;
          };
        };
      };
      # Its private clients come through WireGuard, and its controller runs on
      # another machine.
      nodes.beta = {config, ...}: {
        system.services."idr-etcd-main@beta".idr.etcd = {
          clientPort = 2380;
          awaitAuthentication = true;
          clientNetwork = {
            privateKey = {
              exec = "printf %s EBeCCcZG7ZoiNcVrKeMK/z7kBCu+AtI44PPdw1pc718=";
              secrets = {};
            };
            publicKey = "ux8jp7IGMJlRw4SwkQhC82m5PBLhEXwktRdR3SE7u1c=";
            addresses = [config.networking.primaryIPAddress];
          };
          clients.remote.psk = {
            exec = "printf %s 1PTVYqrcsOcRD1JzkwiHPOgUX2rAXq9zQL3VavabU88=";
            secrets = {};
          };
        };
      };
      nodes.gamma = {pkgs, ...}: {
        environment.systemPackages = [pkgs.openssl];
        system.services.remote = {
          imports = [top.self.modules.service.etcd-proxy];
          idr.etcd.proxy.endpoints.beta = nodes.beta.system.services."idr-etcd-main@beta".idr.etcd.clients.remote.endpoint;
        };
      };
      # A lone member: no peers, no WireGuard, no certificate and no public
      # address. Its controller has no endpoints either.
      nodes.solo = {config, ...}: let
        password = value: {
          exec = "printf %s ${value}";
          secrets = {};
        };
        client = join: {
          imports = [top.self.modules.service.preset];
          idr.network = {inherit join;};
          process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
      in {
        idr.network.physical.enable = true;
        systemd.services.idr-etcd-rbac-private.wantedBy = lib.mkForce [];
        virtualisation.emptyDiskImages = [
          {
            size = 256;
            driveConfig.deviceExtraOpts.serial = "etcd-data";
          }
        ];
        virtualisation.fileSystems."/p1/store" = {
          device = "/dev/disk/by-id/virtio-etcd-data";
          fsType = "ext4";
          autoFormat = true;
        };
        system.services.store = {
          imports = [top.self.modules.service.etcd];
          idr.dataDirs.default = {
            path = "/p1/store";
            requiredMount = true;
          };
          idr.etcd = {
            mode = "host";
            cluster = "private";
            name = "solo";
            clusterToken = "private-test";
          };
          idr.network.links.granted.inbound.client = {
            proto = "tcp";
            port = config.system.services.store.idr.etcd.clientPort;
          };
          # Connects over the member's own loopback.
          idr.network.links.root.proxies.client = {
            listenOnPeer = true;
            listen = "[::1]:2390";
            target = "[::1]:2379";
          };
        };
        idr.network.namespaces = {
          granted = {};
          # Linked, but without a grant.
          refused.links."etcd-private@solo".required = true;
        };
        system.services.granted = client "granted";
        system.services.refused = client "refused";
        idr.etcd.clusters.private.rbac = {
          rootPassword = password "public-test-root";
          roles.application.permissions = [
            {
              target = "/application/";
              prefix = true;
              access = "readwrite";
            }
          ];
          users.application = {
            password = password "public-test-application";
            roles = ["application"];
          };
        };
      };
      testScript = {nodes, ...}: let
        secret = name: nodes.gamma.idr.secrets.${name}.path;
        remote = nodes.beta.system.services."idr-etcd-main@beta".idr.etcd.clients.remote.endpoint.host;
      in ''
        import json

        start_all()
        anonymous = "env -u ETCDCTL_CACERT ETCDCTL_ENDPOINTS=http://{} etcdctl put /foreign written 2>&1"

        # The member answers, and asks for a user.
        def open_with_authentication(machine, command):
            machine.wait_until_succeeds(f"({command} || true) | grep 'user name is empty'", timeout=60)

        with subtest("no client reaches a new member before it has authentication"):
            solo.wait_for_unit("store.service")
            solo.wait_for_unit("granted.service")
            opener = "idr-etcd-authentication-private@solo.service"
            solo.wait_until_succeeds(f"journalctl -u {opener} | grep 'Keeping clients away'", timeout=30)
            address = "${nodes.solo.idr.network.addresses."etcd-private@solo".ipv6}"
            direct = "ip netns exec idr-granted " + anonymous.format(f"[{address}]:2379")
            proxied = anonymous.format("[::1]:2390")
            output = solo.fail(direct)
            assert "connection refused" in output, output
            output = solo.fail(proxied)
            assert "user name" not in output, output
            solo.succeed("systemctl start idr-etcd-rbac-private.service")
            for command in (direct, proxied):
                open_with_authentication(solo, command)
            solo.wait_until_fails(f"systemctl is-active {opener}", timeout=10)

        with subtest("a lone member serves only the namespaces it is linked to, with authentication"):
            for unit in ("granted", "refused"):
                solo.wait_for_unit(f"{unit}.service")

            def private(namespace, command, user="application", host=f"[{address}]"):
                return f"ip netns exec {namespace} env -u ETCDCTL_CACERT ETCDCTL_ENDPOINTS=http://{host}:2379 etcdctl --user={user}:public-test-{user} {command}"

            solo.succeed(private("idr-granted", "put /application/item kept"))
            assert solo.succeed(private("idr-granted", "get /foreign", user="root")) == ""
            solo.fail(private("idr-granted", "put /other denied"))
            solo.fail(private("idr-granted", "get /application/item").replace("--user=application:public-test-application ", ""))
            for namespace in ("idr-refused", "physical"):
                solo.fail(private(namespace, "get /application/item"))
            solo.fail(private("idr-refused", "get /application/item").replace("ip netns exec idr-refused ", ""))
            solo.fail("ip -n physical link show idr-etcd-wg")
            for namespace in ("ip netns exec physical ", ""):
                assert solo.succeed(namespace + "ss -Hltn '( sport = :2379 or sport = :1022 or sport = :1023 )'") == ""

        with subtest("the data of a lone member is on its volume and outlives a reboot"):
            solo.succeed("test /p1/store/data/member -ef /var/lib/private/store/member")
            solo.shutdown()
            solo.start()
            # Without the controller.
            solo.wait_for_unit("store.service")
            solo.wait_for_unit("granted.service")
            get = private("idr-granted", "get /application/item --print-value-only")
            assert solo.wait_until_succeeds(get, timeout=10).strip() == "kept"
            solo.fail("systemctl is-active idr-etcd-rbac-private.service")

        with subtest("a member whose data was replaced gets authentication before clients"):
            solo.succeed("systemctl start idr-etcd-rbac-private.service")
            solo.succeed("systemctl stop store.service", "rm -r /p1/store/data/member", "systemctl start store.service")
            open_with_authentication(solo, direct)
            assert solo.wait_until_succeeds(get, timeout=30) == ""
            assert solo.succeed(private("idr-granted", "get /foreign", user="root")) == ""

        for name, machine in [("alpha", alpha), ("beta", beta), ("gamma", gamma)]:
            machine.wait_for_unit(f"idr-etcd-main@{name}.service")

        with subtest("a member with its controller on another machine keeps remote clients away too"):
            gamma.wait_for_unit("remote.service")
            handshake = "ip netns exec idr-remote wg show all latest-handshakes | grep -Eq '[[:space:]][1-9][0-9]+$'"
            gamma.wait_until_succeeds(handshake, timeout=60)
            tunnel = "ip netns exec idr-remote " + anonymous.format("[${remote.serverAddress}]:${toString remote.clientPort}")
            output = gamma.fail(tunnel)
            assert "connection refused" in output, output
            alpha.succeed("systemctl start idr-etcd-rbac-main.service")
            open_with_authentication(gamma, tunnel)

        admin = "ip netns exec physical etcdctl --user=root:public-test-root "
        application = "ip netns exec physical etcdctl --user=application:public-test-application "
        alpha.wait_until_succeeds(admin + "user get application")
        alpha.succeed("ip -n physical link show idr-etcd-wg", "ip netns exec physical wg show idr-etcd-wg latest-handshakes | grep -Eq '[[:space:]][1-9][0-9]+$'")
        alpha.fail("ip link show idr-etcd-wg")
        controller = "idr-etcd-rbac-main.service"
        reconciled = f"test $(systemctl show {controller} -P SubState) = exited"
        alpha.wait_until_succeeds(reconciled)
        alpha.succeed(application + "put /application/message initial")

        with subtest("merge RBAC users and roles from separate modules into one controller"):
            assert alpha.succeed(
                "systemctl list-units 'idr-etcd-rbac-*' --no-legend --plain | awk '{print $1}'"
            ).splitlines() == [controller]
            assert json.loads(alpha.succeed(admin + "user list --write-out=json"))["users"] == [
                "application", "monitor", "retired", "root"
            ]
            assert json.loads(alpha.succeed(admin + "role list --write-out=json"))["roles"] == [
                "application", "audit", "monitor", "retired", "root"
            ]
            monitor = "ip netns exec physical etcdctl --user=monitor:public-test-application "
            alpha.succeed(admin + "put /status healthy")
            assert alpha.succeed(monitor + "get /status --print-value-only").strip() == "healthy"
            alpha.fail(monitor + "put /status denied", monitor + "get /application/message")
            alpha.succeed(admin + "put /zz last")
            assert alpha.succeed(monitor + "get /zz --print-value-only").strip() == "last"
            alpha.fail(monitor + "get /tail")

        with subtest("enforce prefix, exact-key, and half-open range permissions"):
            alpha.fail("ip netns exec physical etcdctl get /application/message")
            assert alpha.succeed(application + "get /application/message --print-value-only").strip() == "initial"
            alpha.fail(application + "put /application-other denied")
            alpha.succeed(admin + "put /status healthy", admin + "put /range/a first", admin + "put /range/m middle")
            assert alpha.succeed(application + "get /status --print-value-only").strip() == "healthy"
            assert alpha.succeed(application + "get /range/a --print-value-only").strip() == "first"
            assert alpha.succeed(application + "get /range/m --print-value-only").strip() == "middle"
            alpha.fail(application + "put /status denied", application + "get /status/child")
            alpha.fail(application + "get /range/0", application + "get /range/z", application + "put /range/m denied")
            alpha.succeed(application + "put /write-only accepted")
            alpha.fail(application + "get /write-only")

        with subtest("reconcile edited permissions, removed accounts, and undeclared cluster state"):
            alpha.succeed(admin + "user add rogue --new-user-password=public-test-rogue", admin + "role add rogue")
            alpha.succeed(admin + "user grant-role rogue rogue")
            alpha.succeed("/run/current-system/specialisation/permissions/bin/switch-to-configuration test", timeout=180)
            alpha.wait_until_succeeds(admin + "user list --write-out=json | jq -e '.users == [\"application\", \"root\"]'")
            assert json.loads(alpha.succeed(admin + "role list --write-out=json"))["roles"] == ["application", "audit", "root"]
            assert json.loads(alpha.succeed(admin + "user get application --write-out=json"))["roles"] == ["application"]
            assert alpha.succeed(application + "get /application/message --print-value-only").strip() == "initial"
            alpha.fail(application + "put /application/message denied", application + "get /status")
            alpha.fail("ip netns exec physical etcdctl --user=retired:public-test-application get /retired/key")
            alpha.wait_until_succeeds(reconciled)
            old_invocation = alpha.succeed(f"systemctl show {controller} --property=InvocationID --value").strip()
            old_unit = alpha.succeed(f"systemctl show {controller} --property=FragmentPath --value").strip()
            assert old_invocation

        with subtest("reconcile a changed password through its secret restart target"):
            alpha.succeed("/run/booted-system/specialisation/password/bin/switch-to-configuration test", timeout=180)
            new_application = "ip netns exec physical etcdctl --user=application:public-test-updated "
            alpha.wait_until_succeeds(new_application + "get /application/message")
            alpha.wait_until_succeeds(reconciled)
            assert alpha.succeed(new_application + "get /application/message --print-value-only").strip() == "initial"
            alpha.fail(application + "get /application/message")
            # Only the source secret changed; the RBAC controller unit is identical.
            assert alpha.succeed(f"systemctl show {controller} --property=FragmentPath --value").strip() == old_unit
            assert alpha.succeed(f"systemctl show {controller} --property=InvocationID --value").strip() != old_invocation
            assert json.loads(alpha.succeed(admin + "user get root --write-out=json"))["roles"] == ["root"]

        with subtest("change the root password from the machine's previous one, as after a reboot"):
            previous = "/run/idr-secrets/etcd-rbac-main-root-previous"
            remembered = "/run/idr-etcd-rbac-main/root-password"
            alpha.succeed(f"rm {remembered}")
            alpha.succeed("/run/booted-system/specialisation/previous/bin/switch-to-configuration test", timeout=180)
            alpha.wait_until_succeeds(reconciled)
            replaced = "ip netns exec physical etcdctl --user=root:public-test-application "
            alpha.succeed(replaced + "user list")
            alpha.fail(admin + "user list")
            assert alpha.succeed(f"cat {previous}") == "public-test-root"
            assert alpha.succeed(new_application + "get /application/message --print-value-only").strip() == "initial"

        with subtest("forget the previous root password after a day without another run"):
            invocation = alpha.succeed(f"systemctl show {controller} --property=InvocationID --value")
            alpha.succeed("date -s '+25 hours'")
            alpha.wait_until_succeeds(f"test \"$(cat {previous})\" = public-test-application", timeout=30)
            assert alpha.succeed(f"systemctl show {controller} --property=InvocationID --value") == invocation
            alpha.succeed(replaced + "user list")
            assert alpha.succeed(new_application + "get /application/message --print-value-only").strip() == "initial"

        with subtest("change the root password from the one that last worked"):
            alpha.succeed("/run/booted-system/specialisation/root/bin/switch-to-configuration test", timeout=180)
            rotated = "ip netns exec physical etcdctl --user=root:public-test-root-rotated "
            alpha.wait_until_succeeds(rotated + "user list")
            alpha.fail(replaced + "user list")
            alpha.wait_until_succeeds(reconciled)
            assert alpha.succeed(new_application + "get /application/message --print-value-only").strip() == "initial"

        with subtest("a renewed member certificate applies without restarting etcd"):
            member = "idr-etcd-main@gamma.service"
            invocation = gamma.succeed(f"systemctl show {member} --property=InvocationID --value")
            gamma.succeed(
                "cat ${renewed}/cert.pem > \"$(readlink -f ${secret "gamma-cert"})\"",
                "cat ${renewed}/key.pem > \"$(readlink -f ${secret "gamma-cert-key"})\"",
            )
            fingerprint = "openssl x509 -noout -fingerprint -sha256"
            expected = gamma.succeed(f"{fingerprint} -in ${renewed}/cert.pem").strip()
            served = (
                "openssl s_client -connect etcd-gamma.example.test:2379 -servername etcd-gamma.example.test"
                f" </dev/null 2>/dev/null | {fingerprint}"
            )
            gamma.wait_until_succeeds(f"test \"$({served})\" = '{expected}'", timeout=30)
            assert gamma.succeed(f"systemctl show {member} --property=InvocationID --value") == invocation
      '';
    });
  };
}
