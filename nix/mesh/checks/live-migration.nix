top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mesh-live-migration = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      keys = import "${top.inputs.nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
      rootLink = {
        publish.web = {
          proto = "tcp";
          sources = top.idr-lib.allNetworks;
          port = 8081;
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-live-migration";
      nodes.alpha.system.services.app.idr.mesh.peers."aaaaaaaaaaaa".psk = meshFixture.secret "psk";
      nodes.beta = {
        idr.mesh.templates.guest = {
          id = "aaaaaaaaaaaa";
          peers.${meshFixture.instances.alpha.id}.psk = meshFixture.secret "psk";
        };
        virtualisation.vlans = [1 2];
        idr.network.physical.excludedInterfaces = ["eth2"];
        virtualisation.writableStore = true;
        networking.useNetworkd = true;
        services.resolved.enable = false;
        networking.firewall.filterForward = true;
        services.openssh.enable = true;
        users.users.root.openssh.authorizedKeys.keys = [keys.snakeOilEd25519PublicKey];
        networking.firewall.allowedTCPPorts = [8081];
        environment.systemPackages = [pkgs.tmux];
        system.services.app.idr.network.links.root.names = ["host.test"];
        systemd.services.host-http = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.busybox} httpd -f -p [::]:8081 -h ${pkgs.writeTextDir "index.html" "host"}";
        };
        system.services.app.idr.network.links.physical.publish.web = {
          proto = "tcp";
          sources = top.idr-lib.allNetworks;
          port = 8080;
        };
        specialisation.live.configuration.idr.network = {
          physical.enable = true;
          physical.liveMigration = true;
          interfaces.private = {
            namespace = "app";
            match.macAddress = "52:54:00:12:02:02";
          };
          namespaces.root.links.physical = rootLink;
        };
        specialisation.normal.configuration.idr.network = {
          physical.enable = true;
          namespaces.root.links.physical = rootLink;
          namespaces.physical.links.app.names = ["private.test"];
        };
        specialisation.normal.configuration.system.services.lookup = {
          idr.network.placement = "physical";
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
        specialisation.incomplete.configuration = {
          services.openssh.ports = [2223];
          idr.network = {
            physical.enable = true;
            activationTimeoutSeconds = 10;
            namespaces.root.links.physical = rootLink;
            namespaces.gateway.links.physical.publish.web = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 8888;
            };
            interfaces.missing = {
              namespace = "gateway";
              match.macAddress = "02:00:00:aa:bb:cc";
            };
          };
        };
      };
      testScript =
        meshFixture.script
        + ''
          setup_mesh()
          def switch(generation):
              beta.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=240)

          def invocation(unit):
              return beta.succeed(f"systemctl show {unit} --property=InvocationID --value").strip()

          workload = invocation("app.service")
          namespace = invocation("idr-mesh-netns@app.service")
          wg = "ip netns exec idr-mesh-app wg show idr-mesh"
          device = "ip -n idr-mesh-app -j link show dev idr-mesh"
          index = json.loads(beta.succeed(device))[0]["ifindex"]
          root_link = "ip -n idr-mesh-app -j link show dev idr-publish"
          root_index = json.loads(beta.succeed(root_link))[0]["ifindex"]
          beta.succeed("ip -n idr-mesh-app -6 address add fd00:42::1/128 dev idr-mesh",
                       "ip -n idr-mesh-app -6 route add fd00:43::/64 dev idr-mesh metric 77")
          key = beta.succeed(wg + " public-key").strip()
          port = beta.succeed(wg + " listen-port").strip()
          socket = f"ss -uln 'sport = :{port}' | grep ':{port} '"
          beta.succeed(socket, "ip link show eth1")
          beta.fail("systemctl cat idr-physical-live-migration.service")
          alpha.wait_until_succeeds(request("beta"))

          # A namespace that a runtime attached moves along too.
          attached = f"idr-attached-{'a' * 64}-guest"
          beta.succeed("ip netns add caller", "ip -n caller link set lo up", f"idr-mesh ctl attach guest {'a' * 64} /run/netns/caller")
          wait_registered(beta, attached)
          alpha_app = json.loads(alpha.succeed(inside("ip -json -6 address show dev idr-mesh")))[0]["addr_info"][0]["local"]
          outbound = f"ip netns exec caller curl --noproxy '*' -fsS --connect-timeout 2 http://[{alpha_app}]:8080/"
          assert beta.wait_until_succeeds(outbound).strip() == "alpha"

          # Start the switch over the uplink it will move. tmux keeps it on
          # the guest while the SSH connection's network path changes.
          alpha.succeed("install -m 0600 ${keys.snakeOilEd25519PrivateKey} /tmp/test-key")
          ssh = "ssh -n -i /tmp/test-key -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=accept-new root@192.168.1.2 "
          run_switch = "${pkgs.writers.writeNu "switch-live" ''
            let result = (^nixos-rebuild switch --store-path /run/booted-system/specialisation/live --no-reexec out+err>| complete)
            $result.stdout | save /run/live-switch.log
            $result.exit_code | into string | save /run/live-switch-status
          ''}"
          alpha.succeed(ssh + f"tmux new-session -d -s migration {run_switch}")
          beta.wait_until_succeeds("test -s /run/live-switch-status", timeout=240)
          assert beta.succeed("cat /run/live-switch-status").strip() == "0", beta.succeed("cat /run/live-switch.log")
          alpha.wait_until_succeeds(ssh + "'test /proc/self/ns/net -ef /proc/1/ns/net'")
          assert alpha.succeed(ssh + "'echo $SSH_CONNECTION'").split()[0] == "192.168.1.1"
          assert alpha.succeed("curl -fsS --max-time 3 http://192.168.1.2:8081/").strip() == "host"
          migration = invocation("idr-physical-live-migration")
          assert migration
          beta.succeed("systemctl is-active --quiet idr-physical-live-migration", "ip -n physical link show eth1", "ip netns exec physical " + socket)
          beta.fail("ip link show eth1", socket)
          assert json.loads(beta.succeed(device))[0]["ifindex"] == index
          assert json.loads(beta.succeed(root_link))[0]["ifindex"] == root_index
          beta.succeed("ip -n idr-mesh-app link show idr-uplink")
          beta.fail("ip -n idr-mesh-app -o link show | grep ' idrn'")
          beta.succeed("ip -n idr-mesh-app -6 address show dev idr-mesh | grep fd00:42::1/128",
                       "ip -n idr-mesh-app -6 route show fd00:43::/64 | grep 'dev idr-mesh.*metric 77'")
          assert beta.succeed(wg + " public-key").strip() == key
          assert beta.succeed(wg + " listen-port").strip() == port
          alpha.wait_until_succeeds(request("beta"))
          beta.wait_until_succeeds(request("alpha"))
          assert beta.wait_until_succeeds(outbound, timeout=60).strip() == "alpha"
          alpha.wait_until_succeeds("curl --noproxy '*' -fsS --max-time 3 http://192.168.1.2:8080/")
          alpha.wait_until_succeeds("ssh-keyscan -T 3 192.168.1.2 2>/dev/null | grep ssh-")

          beta.succeed("systemctl restart systemd-networkd")
          assert alpha.succeed("curl -fsS --max-time 3 http://192.168.1.2:8081/").strip() == "host"
          # The SSH probe's user manager can exit while the next switch
          # lists its units. Wait for logout to finish.
          beta.wait_until_succeeds("systemctl show user@0.service -p ActiveState --value | grep -Fx inactive", timeout=60)
          switch("live")
          assert invocation("idr-physical-live-migration") == migration
          beta.succeed("ip -n idr-mesh-app link show private | grep -i 52:54:00:12:02:02")
          switch("normal")
          beta.succeed("ip -o link show eth2 | grep 'group default'")
          beta.fail("ip -n physical link show eth2", "systemctl is-active systemd-resolved")
          beta.wait_for_unit("lookup.service")
          for host in ("private.test", "app.link.idr"):
              beta.succeed(inside(f"getent hosts {host} | grep ^fd", "lookup"))
          beta.fail("systemctl cat idr-physical-live-migration.service")
          beta.succeed("ip netns exec physical " + socket)
          alpha.succeed(request("beta"))
          assert invocation("app.service") == workload
          assert invocation("idr-mesh-netns@app.service") == namespace
          with subtest("a missing gateway cannot block a new management port"):
              beta.fail("/run/booted-system/specialisation/incomplete/bin/switch-to-configuration test", timeout=120)
              beta.succeed("idr-network status | grep -F 'gateway/missing'")
              alpha.succeed(ssh.replace("root@", "-p 2223 root@") + "'test /proc/self/ns/net -ef /proc/1/ns/net'")
              alpha.fail(ssh + "true")
        '';
    });
  };
}
