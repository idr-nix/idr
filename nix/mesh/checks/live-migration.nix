top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mesh-live-migration = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      keys = import "${top.inputs.nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
      rootLink = {
        enable = true;
        publish = [
          {
            proto = "tcp";
            port = 8081;
          }
        ];
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-live-migration";
      nodes.beta = {
        virtualisation.writableStore = true;
        networking.useNetworkd = true;
        networking.firewall.filterForward = true;
        services.openssh.enable = true;
        users.users.root.openssh.authorizedKeys.keys = [keys.snakeOilEd25519PublicKey];
        networking.firewall.allowedTCPPorts = [8081];
        environment.systemPackages = [pkgs.tmux];
        systemd.services.host-http = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.busybox} httpd -f -p [::]:8081 -h ${pkgs.writeTextDir "index.html" "host"}";
        };
        system.services.app.idr.mesh.publish = [
          {
            proto = "tcp";
            port = 8080;
          }
        ];
        specialisation.live.configuration.idr.network.physical = {
          enable = true;
          liveMigration = true;
          inherit rootLink;
        };
        specialisation.normal.configuration.idr.network.physical = {
          enable = true;
          inherit rootLink;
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
          beta.succeed("ip -n idr-mesh-app -6 address add fd00:42::1/128 dev idr-mesh",
                       "ip -n idr-mesh-app -6 route add fd00:43::/64 dev idr-mesh metric 77")
          key = beta.succeed(wg + " public-key").strip()
          port = beta.succeed(wg + " listen-port").strip()
          socket = f"ss -uln 'sport = :{port}' | grep ':{port} '"
          beta.succeed(socket, "ip link show eth1")
          beta.fail("systemctl cat idr-physical-live-migration.service")
          alpha.wait_until_succeeds(request("beta"))

          # Start the switch over the uplink it will move. tmux keeps it on
          # the guest while sshd changes to socket activation in physical.
          alpha.succeed("install -m 0600 ${keys.snakeOilEd25519PrivateKey} /tmp/test-key")
          ssh = "ssh -i /tmp/test-key -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=accept-new root@192.168.1.2 "
          run_switch = "${pkgs.writers.writeNu "switch-live" ''
            let result = (^nixos-rebuild switch --store-path /run/booted-system/specialisation/live --no-reexec out+err>| complete)
            $result.stdout | save /run/live-switch.log
            $result.exit_code | into string | save /run/live-switch-status
          ''}"
          alpha.succeed(ssh + f"tmux new-session -d -s migration {run_switch}")
          beta.wait_until_succeeds("test -s /run/live-switch-status", timeout=240)
          assert beta.succeed("cat /run/live-switch-status").strip() == "0", beta.succeed("cat /run/live-switch.log")
          alpha.wait_until_succeeds(ssh + "true")
          assert alpha.succeed("curl -fsS --max-time 3 http://192.168.1.2:8081/").strip() == "host"
          migration = invocation("idr-physical-live-migration")
          assert migration
          beta.succeed("systemctl is-active --quiet idr-physical-live-migration", "ip -n physical link show eth1", "ip netns exec physical " + socket)
          beta.fail("ip link show eth1", socket)
          assert json.loads(beta.succeed(device))[0]["ifindex"] == index
          beta.succeed("ip -n idr-mesh-app -6 address show dev idr-mesh | grep fd00:42::1/128",
                       "ip -n idr-mesh-app -6 route show fd00:43::/64 | grep 'dev idr-mesh.*metric 77'")
          assert beta.succeed(wg + " public-key").strip() == key
          assert beta.succeed(wg + " listen-port").strip() == port
          alpha.wait_until_succeeds(request("beta"))
          beta.wait_until_succeeds(request("alpha"))
          alpha.wait_until_succeeds("curl --noproxy '*' -fsS --max-time 3 http://192.168.1.2:8080/")
          alpha.wait_until_succeeds("ssh-keyscan -T 3 192.168.1.2 2>/dev/null | grep ssh-")

          beta.succeed("systemctl restart systemd-networkd")
          assert alpha.succeed("curl -fsS --max-time 3 http://192.168.1.2:8081/").strip() == "host"
          switch("live")
          assert invocation("idr-physical-live-migration") == migration
          switch("normal")
          beta.fail("systemctl cat idr-physical-live-migration.service")
          beta.succeed("ip netns exec physical " + socket)
          alpha.succeed(request("beta"))
          assert invocation("app.service") == workload
          assert invocation("idr-mesh-netns@app.service") == namespace
        '';
    });
  };
}
