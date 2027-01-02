# A laptop follows a machine through a changed DHCP address and a rotated key,
# while another device on the network claims to be that machine.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.connectivity-lan = pkgs.testers.runNixOSTest ({nodes, ...}: let
      # The public test keys of RFC 8032, section 7.1.
      keys = [
        {
          publicKey = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=";
          private = "MC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g";
        }
        {
          publicKey = "PUAXw+hDiVqStwqnTRt+vJyYLM8uxJaMwM1V8Sr0Zgw=";
          private = "MC4CAQAwBQYDK2VwBCIEIEzNCJso/5banbbDRuwRTg9bijGfNaumJNqM9u1PuKb7";
        }
      ];
      identity = key: "printf '%s\\n' '-----BEGIN PRIVATE KEY-----' ${key.private} '-----END PRIVATE KEY-----'";
      retainFor = 60;
      first = lib.head keys;
      second = lib.last keys;
      idOf = key: builtins.substring 0 32 (builtins.hashString "sha256" "idr-lan-discovery:${key.publicKey}");
      device = {
        imports = [top.inputs.sops-nix.nixosModules.sops top.self.modules.nixos.connectivity];
        virtualisation.memorySize = 1536;
        idr.network.physical.enable = true;
        services.resolved.enable = true;
        networking.useNetworkd = true;
        networking.nftables.enable = true;
        networking.interfaces.eth1 = {
          useDHCP = true;
          ipv4.addresses = lib.mkForce [];
          ipv6.addresses = lib.mkForce [];
        };
      };
    in {
      name = "connectivity-lan";
      globalTimeout = 10 * 60;

      nodes.alpha = {config, ...}: {
        imports = [device];
        idr.secrets.signing.exec = lib.mkDefault (identity first);
        idr.connectivity.lan = {
          advertise = true;
          inherit retainFor;
          identity = config.idr.secrets.signing;
          publicKey = lib.mkDefault first.publicKey;
        };
        specialisation.rotated.configuration = {
          idr.secrets.signing.exec = identity second;
          idr.connectivity.lan.publicKey = second.publicKey;
        };
      };

      nodes.laptop = {
        imports = [device (lib.modules.importApply ../../../telemetry/checks/collector.nix {inherit top;})];
        idr.connectivity.lan.peers.alpha = lib.mkDefault nodes.alpha.idr.connectivity.lan.endpoint;
        specialisation.rotated.configuration.idr.connectivity.lan.peers.alpha = {
          inherit retainFor;
          inherit (second) publicKey;
        };
        # Other names go to the router, which logs them.
        idr.network.namespaces.root.dns.upstream = "physical";
        idr.network.namespaces.app.dns.zones."lan.idr".upstream = "physical";
        system.services.app = {
          idr.network.join = "app";
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
        # Every list of addresses that a program could have read.
        systemd.services.published = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = pkgs.writers.writePython3 "published" {} ''
            import time

            last = None
            while True:
                try:
                    with open("/run/idr-connectivity-lan/peers.json") as f:
                        now = f.read()
                except FileNotFoundError:
                    now = None
                if now is not None and now != last:
                    print(now.strip(), flush=True)
                    last = now
                time.sleep(0.05)
          '';
        };
      };

      nodes.router = {
        networking.firewall.enable = false;
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "fd50:1d::1";
            prefixLength = 64;
          }
        ];
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            interface = "eth1";
            bind-interfaces = true;
            no-resolv = true;
            log-queries = true;
            address = "/outside.test/192.0.2.80";
            dhcp-authoritative = true;
            enable-ra = true;
            dhcp-range = ["192.168.1.100,192.168.1.199,1h" "fd50:1d::,ra-only"];
            dhcp-hostsfile = "/run/reservations";
          };
        };
        systemd.services.dnsmasq.unitConfig.ConditionPathExists = "/run/reservations";
        systemd.services."impostor@" = {
          environment.PYTHONUNBUFFERED = "1";
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${./impostor.py} eth1 %i";
        };
      };

      testScript = ''
        import json

        old, new = "192.168.1.50", "192.168.1.51"

        def published():
            return json.loads(laptop.succeed("cat /run/idr-connectivity-lan/peers.json"))["peers"]["alpha"]

        def history():
            lines = laptop.succeed("journalctl -u published -o cat --output-fields=MESSAGE | grep '^{' || true").splitlines()
            return [json.loads(line)["peers"]["alpha"] for line in lines]

        def real():
            held = json.loads(alpha.succeed("ip -n physical -j address show dev eth1 scope global"))
            return {entry["local"] for link in held for entry in link.get("addr_info", []) if "local" in entry}

        def wait_for_addresses(ipv4, timeout=60):
            laptop.wait_until_succeeds(
                "grep -F '[\"" + ipv4 + "\",\"fd50:1d:' /run/idr-connectivity-lan/peers.json", timeout=timeout)
            assert set(published()) <= real(), (published(), real())

        def reserve(address):
            mac = json.loads(alpha.succeed("ip -n physical -j link show dev eth1"))[0]["address"]
            router.succeed(f"echo '{mac},{address}' > /run/reservations")

        alpha.start()
        router.start()
        alpha.wait_until_succeeds("ip -n physical link show dev eth1")
        router.wait_for_unit("network.target")
        reserve(old)
        router.succeed("systemctl restart dnsmasq", "systemctl start impostor@192.168.1.3_" + old)

        with subtest("the machine is found on both families while an impostor claims its identity"):
            laptop.start()
            wait_for_addresses(old, timeout=120)
            assert "61053" not in laptop.succeed("ip netns exec physical nft list ruleset")
            assert "61053" in alpha.succeed("ip netns exec physical nft list ruleset")
            router.wait_until_succeeds("journalctl -u impostor@* -o cat | grep relayed", timeout=30)

        with subtest("only this machine answers for the names"):
            # Discovery can publish before the namespace resolver starts.
            laptop.wait_for_unit("app.service")
            # The root namespace has no address of its own, for which getent hides all.
            for family, address in zip(["ahostsv4", "ahostsv6"], published()):
                laptop.succeed(f"getent --no-addrconfig {family} alpha.lan.idr | grep -F '{address} '")
            laptop.succeed(f"nsenter -t $(systemctl show -P MainPID app) -m -n getent --no-addrconfig ahostsv4 alpha.lan.idr | grep -F '{old} '")
            laptop.succeed(f"ip netns exec physical ping -c 1 -W 2 {old}")
            laptop.wait_until_succeeds("getent hosts outside.test | grep -F 192.0.2.80", timeout=20)
            laptop.fail("getent ahosts unknown.lan.idr", "getent ahosts lan.idr")
            router.succeed("journalctl -u dnsmasq | grep 'outside.test'")
            router.fail("journalctl -u dnsmasq | grep 'lan.idr'")

        with subtest("a changed DHCP address replaces the old one, which the impostor takes over"):
            alpha.block()
            reserve(new)
            router.succeed("systemctl reload dnsmasq")
            laptop.wait_until_succeeds("grep -F '\"alpha\":[]' /run/idr-connectivity-lan/peers.json", timeout=40)
            router.succeed(f"ip address add {old}/24 dev eth1", f"systemctl start impostor@{old}_{new}")
            seen = len(history())
            alpha.unblock()
            wait_for_addresses(new, timeout=90)
            router.wait_until_succeeds(f"journalctl -u impostor@{old}_{new} -o cat | grep relayed", timeout=60)
            laptop.succeed(f"getent --no-addrconfig ahostsv4 alpha.lan.idr | grep -F '{new} '")
            assert not any(old in addresses for addresses in history()[seen:]), history()

        with subtest("the key rotates without a gap, one machine after the other"):
            wait_for_addresses(new)
            before = published()
            seen = len(history())
            switch = "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
            for machine in [alpha, laptop]:
                machine.succeed(switch)
                machine.succeed("systemctl is-active idr-connectivity-lan")
            # Privacy and stable IPv6 addresses can finish DAD at different times.
            after = history()[seen:] + [published()]
            held = real()
            assert all(set(before) <= set(addresses) <= held for addresses in after), after

        with subtest("the old key ends with its retention"):
            directory = "/run/idr-secrets"
            alpha.wait_until_succeeds(f"cmp ${nodes.alpha.idr.connectivity.lan.identity.path} {directory}/lan-identity-previous", timeout=90)
            laptop.wait_until_succeeds(f"cmp {directory}/lan-peer-current-alpha {directory}/lan-peer-previous-alpha", timeout=90)
            laptop.wait_until_succeeds("grep '^idr_lan_signatures_rejected_total [1-9]' /run/idr-telemetry/files/*/discovery.prom", timeout=60)
            claims = f"journalctl -u impostor@{old}_{new} -o cat --since @{router.succeed('date +%s').strip()}"
            laptop.succeed("rm /run/idr-connectivity-lan/peers.json", "systemctl kill -s KILL idr-connectivity-lan")
            wait_for_addresses(new)
            router.wait_until_succeeds(f"{claims} | grep 'claimed ${idOf second}'", timeout=30)
            router.fail(f"{claims} | grep 'claimed ${idOf first}'")

        with subtest("the impostor was never published, and stopping withdraws the addresses"):
            assert not any("192.168.1.3" in addresses for addresses in history()), history()
            laptop.succeed("systemctl stop idr-connectivity-lan.socket idr-connectivity-lan.service")
            assert published() == []

        with subtest("as VMs on one link, the laptop finds the machine only in its own workspace"):
            # What the runner of local VMs gives a machine.
            def enter(machine, workspace, host):
                address = f"fd42:8844:1234:{workspace[:4]}:{workspace[4:]}::{host}"
                machine.succeed(
                    "mkdir -p /run/credstore",
                    f"printf %s {workspace} > /run/credstore/idr.workspace-id",
                    "ip -n physical address flush dev eth1 to fd42:8844:1234::/48",
                    f"ip -n physical address add {address}/48 dev eth1 nodad",
                    "systemctl restart idr-connectivity-lan",
                )
                return address

            # A VM has no other address to send from.
            for machine in [laptop, alpha]:
                machine.succeed("ip -n physical addrlabel add prefix fd42:8844:1234::/48 label 99")
            enter(laptop, "aaaa1111", "1")
            here = enter(alpha, "aaaa1111", "a")
            laptop.wait_until_succeeds(f"grep -F '\"alpha\":[\"{here}\"]' /run/idr-connectivity-lan/peers.json", timeout=90)
            there = enter(alpha, "bbbb2222", "a")
            laptop.wait_until_succeeds("grep -F '\"alpha\":[]' /run/idr-connectivity-lan/peers.json", timeout=60)
            laptop.sleep(20)
            assert published() == []
            # Only the workspace kept the two apart.
            for machine in [alpha, laptop]:
                machine.succeed("rm /run/credstore/idr.workspace-id", "systemctl restart idr-connectivity-lan")
            laptop.wait_until_succeeds(f"grep -F '\"{there}\"' /run/idr-connectivity-lan/peers.json", timeout=90)
      '';
    });
  };
}
