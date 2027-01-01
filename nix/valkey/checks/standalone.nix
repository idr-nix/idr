# A standalone Valkey service on beta, and the shop on alpha as its client
# over the mesh: what the shop's user may do, TLS with the mesh's
# certificate, a secret in the settings, passwords, rules and a setting
# changed by reloads, a restore from a copy of the data, and the last password
# removed and passwords added again. A person on beta logs in through alpha's
# ingress by a certificate that names their group.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.valkey-standalone = pkgs.testers.runNixOSTest ({
      valkeyFixture,
      nodes,
      ...
    }: let
      inherit (valkeyFixture) value psk application;
      dbId = "444444444444";
      shopId = "555555555555";
      gatewayId = "c0c0c0c0c0c0";
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      # People's authority, and a person's certificate with the group's URI.
      people = pkgs.runCommand "valkey-people" {nativeBuildInputs = [pkgs.step-cli];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step certificate create "People" root.crt root.key --profile root-ca --no-password --insecure --not-after 87600h
        step certificate create alice@example.test alice.crt alice.key --profile leaf --ca root.crt --ca-key root.key \
          --san alice@example.test --san urn:idr:group:analysts --no-password --insecure --not-after 87600h
        chmod 0644 *.key
      '';
      old = value "shop-password-old";
      new = value "shop-password-new";
      narrow = ["on" "~orders:*" "&orders:*" "+@all" "-@admin" "+role"];
      orders = {
        passwords ? [old],
        rules ? narrow,
        maxmemory ? "64mb",
      }: {config, ...}: {
        imports = [top.self.modules.service.valkey];
        idr.mesh.id = dbId;
        idr.dataDirs.default.path = "/srv/orders";
        idr.mesh.tls = {
          caSecret = value "orders-ca-passphrase";
          certificates.valkey.names = ["${dbId}.mesh" "valkey.example.test"];
        };
        idr.secrets.zone = value "zone-from-a-secret";
        idr.envoy.gateways.public = {
          id = gatewayId;
          inherit psk;
        };
        idr.valkey = {
          settings = {
            inherit maxmemory;
            availability-zone = config.idr.secrets.zone;
            tls-port = 6380;
            tls-cert-file = config.idr.mesh.tls.certificates.valkey.cert;
            tls-key-file = config.idr.mesh.tls.certificates.valkey.key;
            tls-auth-clients = "optional";
            tls-auth-clients-user = "URI";
            tls-ca-cert-file = "${people}/root.crt";
          };
          users."urn:idr:group:analysts".rules = ["on" "~orders:*" "+@read"];
          gateways.public = ["valkey.example.test"];
          clients.shop = {
            meshId = shopId;
            inherit psk passwords rules;
          };
        };
      };
      passwords = lib.findFirst (secret: (secret.source.identity or null) == "svc-orders--idr-valkey-passwords") (throw "The orders service gathers no passwords.") nodes.beta.system.services.orders.idr.secrets-used;
      client = nodes.alpha.system.services.shop.idr.valkey-client.shop;
      proxy = nodes.alpha.system.services.cashier.idr.valkey-client.shop.primaryProxy;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "valkey-standalone";

      nodes = {
        alpha = {
          system.services.shop = {
            imports = [top.self.modules.service.mesh nodes.beta.system.services.orders.idr.valkey.clients.shop.module application];
            idr.mesh.id = shopId;
          };
          # As the base preset sets it.
          networking.firewall.filterForward = true;
          system.services.gateway = {
            imports = [top.self.modules.service.envoy nodes.beta.system.services.orders.idr.envoy.gateways.public.module];
            idr.network.links.physical.publish.https = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 443;
            };
            idr.mesh = {
              id = gatewayId;
            };
            idr.envoy.resources.listeners = [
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
              }
            ];
          };
          system.services.cashier = {config, ...}: let
            local = config.idr.valkey-client.shop.primaryProxy;
          in {
            imports = [top.self.modules.service.mesh nodes.beta.system.services.orders.idr.valkey.clients.shop.module];
            idr.mesh.id = shopId;
            idr.valkey-client.shop.primaryProxy = {
              enable = true;
              localPassword = value "local-login";
            };
            process.argv = [
              (lib.getExe pkgs.python3)
              (toString (pkgs.writeText "cashier.py" (builtins.readFile ./cashier.py)))
              local.socketPath
              local.localPassword.path
            ];
            systemd.service.serviceConfig = {
              DynamicUser = true;
              RuntimeDirectory = "cashier";
            };
          };
          specialisation.rotated.configuration.system.services.cashier.idr.secrets.valkey-shop = lib.mkForce new;
          # The shop's deployment with the new password.
          specialisation.rotated.configuration.system.services.shop.idr.secrets.valkey-shop = lib.mkForce new;
        };
        beta = {
          # The person, outside the mesh.
          networking.extraHosts = "192.168.1.1 valkey.example.test";
          system.services.orders = orders {};
          specialisation = lib.mapAttrs (_: changes: {configuration.system.services.orders = lib.mkForce (orders changes);}) {
            both.passwords = [old new];
            swapped.passwords = [new old];
            narrowed = {
              passwords = [new];
              rules = narrow ++ ["-del"];
              maxmemory = "96mb";
            };
            passwordless.passwords = [];
          };
        };
      };

      testScript = ''
        ${valkeyFixture.script}
        client = json.loads('${builtins.toJSON {
          inherit (client) host user tlsPort;
          password = client.password.path;
        }}')

        def shop(command, password=None, extra=""):
            if password is None:
                return app_cli(alpha, client, command, extra)
            return in_app(alpha, f"valkey-cli --no-auth-warning -h {client['host']} --user {client['user']} --pass {password} --raw {extra} {command}")

        def switch(machine, specialisation):
            machine.succeed(f"/run/booted-system/specialisation/{specialisation}/bin/switch-to-configuration test")

        def pid(machine, unit):
            return machine.succeed(f"systemctl show {unit}.service -P MainPID").strip()

        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")

        with subtest("the shop writes and reads as its user, within its rules"):
            beta.wait_for_unit("orders.service")
            alpha.wait_for_unit("shop.service")
            try:
                alpha.wait_until_succeeds(shop("SET orders:1 first") + " | grep -x OK", timeout=120)
            except Exception:
                dump(beta)
                raise
            alpha.succeed(shop("GET orders:1") + " | grep -x first")
            alpha.succeed(shop("ROLE") + " | head -n 1 | grep -x master")
            alpha.succeed(shop("SET other:1 x") + " | grep NOPERM")
            alpha.succeed(shop("CONFIG GET maxmemory") + " | grep NOPERM")
            # As default, which may ask for the role alone, for the gateway.
            alpha.succeed(in_app(alpha, f"valkey-cli -h {client['host']} --raw PING") + " | grep NOPERM")

        with subtest("TLS with the mesh's certificate, which the shop trusts"):
            alpha.wait_until_succeeds(app_cli(alpha, client, "GET orders:1", f"--tls -p {client['tlsPort']} --cacert /etc/ssl/certs/ca-certificates.crt") + " | grep -x first", timeout=60)

        with subtest("a person logs in through the ingress by a certificate, within the group's rules"):
            alpha.wait_for_unit("gateway.service")
            alpha.wait_until_succeeds("curl --silent --unix-socket /run/idr-envoy-gateway/admin http://localhost/stats | grep -q '^cluster.${dbId}-valkey.membership_healthy: 1$'", timeout=90)
            person = "valkey-cli --tls --insecure --sni valkey.example.test -h valkey.example.test -p 443 --raw"
            certificate = "--cert ${people}/alice.crt --key ${people}/alice.key"
            beta.wait_until_succeeds(f"{person} {certificate} GET orders:1 | grep -x first", timeout=30)
            beta.succeed(f"{person} {certificate} SET orders:2 x | grep 'NOPERM User urn:idr:group:analysts'")
            # Without a certificate, as default, which asks for the role alone.
            beta.succeed(f"{person} GET orders:1 | grep 'NOPERM User default'")

        with subtest("the administrator's tool, and a secret in the settings"):
            beta.succeed("idr-valkey-cli orders --raw INFO keyspace | grep -q keys=1")
            assert admin(beta, "CONFIG GET availability-zone").splitlines()[1] == "zone-from-a-secret"
            beta.fail("grep -r zone-from-a-secret $(nix-store -qR $(readlink -f /etc/system-services/orders/valkey.json))")
            beta.fail("grep -r shop-password-old $(nix-store -qR $(readlink -f /etc/system-services/orders/valkey.json))")

        with subtest("a new password, narrower rules and a setting apply by reload"):
            alpha.wait_for_file("/run/cashier/ready")
            cashier = pid(alpha, "cashier")
            client_socket = "${proxy.socketPath}"
            assert "WRONGPASS" in alpha.succeed(in_app(alpha, f"valkey-cli -s {client_socket} PING", "cashier"))
            server = pid(beta, "orders")
            switch(beta, "both")
            alpha.succeed(shop("GET orders:1", "shop-password-old") + " | grep -x first")
            alpha.succeed(shop("GET orders:1", "shop-password-new") + " | grep -x first")
            switch(beta, "swapped")
            shop_pid = pid(alpha, "shop")
            switch(alpha, "rotated")
            alpha.wait_until_succeeds(f"test $(systemctl show shop.service -P MainPID) != {shop_pid}")
            alpha.wait_until_succeeds(shop("GET orders:1") + " | grep -x first", timeout=30)
            alpha.succeed(in_app(alpha, f"cat {client['password']}") + " | grep -x shop-password-new")
            switch(beta, "narrowed")
            alpha.succeed(shop("GET orders:1", "shop-password-old") + " 2>&1 | grep WRONGPASS")
            alpha.succeed(shop("DEL orders:1") + " | grep NOPERM")
            # The old password no longer works, so this fresh login proves the
            # proxy picked up the new one. EXEC uses the pre-rotation connection.
            alpha.wait_until_succeeds(in_app(alpha, f"valkey-cli -s {client_socket} --no-auth-warning -a local-login GET orders:1", "cashier") + " | grep -x first", timeout=30)
            alpha.succeed("touch /run/cashier/finish")
            alpha.wait_for_file("/run/cashier/committed", timeout=20)
            assert pid(alpha, "cashier") == cashier
            assert admin(beta, "CONFIG GET maxmemory").splitlines()[1] == str(96 * 1024 * 1024)
            assert pid(beta, "orders") == server, "The server restarted for passwords, rules or a setting."

        with subtest("a restore from a copy of the data"):
            admin(beta, "SAVE")
            beta.succeed("cp -a /srv/orders/data /srv/orders-copy")
            admin(beta, "FLUSHALL")
            beta.succeed("systemctl stop orders.service")
            beta.succeed("rm -rf /srv/orders/data/* && cp -a /srv/orders-copy/. /srv/orders/data/")
            beta.succeed("systemctl start orders.service")
            alpha.wait_until_succeeds(shop("GET orders:1") + " | grep -x first", timeout=60)

        with subtest("without the last password, certificates still log in to the same data"):
            alpha.succeed(shop("SET orders:2 second") + " | grep -x OK")
            switch(beta, "passwordless")
            beta.wait_until_succeeds(f"{person} {certificate} MGET orders:1 orders:2 | paste -sd, | grep -x first,second", timeout=60)
            alpha.wait_until_succeeds(shop("GET orders:1", "shop-password-new") + " 2>&1 | grep WRONGPASS", timeout=30)
            beta.succeed("test ! -e ${passwords.path}")
            assert "${passwords.group}" not in beta.succeed("systemctl show orders.service -P SupplementaryGroups").split()
            assert admin(beta, "SET orders:3 third") == "OK"

        with subtest("passwords added again log in to the same data"):
            switch(beta, "swapped")
            alpha.wait_until_succeeds(shop("MGET orders:1 orders:2 orders:3") + " | paste -sd, | grep -x first,second,third", timeout=60)
            alpha.succeed(shop("GET orders:1", "shop-password-old") + " | grep -x first")
      '';
    });
  };
}
