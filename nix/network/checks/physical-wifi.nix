top: {...}: {
  perSystem = {pkgs, ...}: {
    checks.physical-wifi = pkgs.testers.runNixOSTest {
      name = "physical-wifi";
      nodes.machine = {lib, ...}: {
        imports = [(lib.modules.importApply ../physical/physical.nix top)];
        environment.systemPackages = [pkgs.iw pkgs.wpa_supplicant];
        networking.wireless = {
          enable = lib.mkOverride 9 true; # QEMU VMs normally disable Wi-Fi.
          userControlled = true;
          networks.test.psk = "test-password";
        };
        specialisation.physical.configuration.idr.network.physical = {
          enable = true;
          liveMigration = true;
          excludedInterfaces = ["ap0"];
        };
      };

      testScript = ''
        machine.wait_for_unit("multi-user.target")
        machine.succeed("modprobe mac80211_hwsim radios=1", "udevadm settle")
        station = machine.succeed("iw dev | awk '/Interface/ { print $2 }'").strip()
        machine.succeed(f"iw dev {station} interface add ap0 type __ap",
                        f"iw dev {station} interface add wlan-extra type managed",
                        "udevadm settle")
        machine.succeed("/run/booted-system/specialisation/physical/bin/switch-to-configuration test")
        machine.wait_for_unit("idr-physical-live-migration.service")
        machine.fail(f"ip link show dev {station}", "ip link show dev ap0", "ip link show dev wlan-extra")
        machine.succeed(f"ip -n physical -o link show dev {station} | grep 'group 4271'",
                        "ip -n physical -o link show dev wlan-extra | grep 'group 4271'",
                        "ip -n physical -o link show dev ap0 | grep 'group default'")

        # Repeating either request must preserve the station and private AP.
        machine.succeed(f"systemctl start idr-physical-uplink@{station}.service idr-physical-uplink@ap0.service idr-physical-uplink@wlan-extra.service",
                        "ip -n physical -o link show dev ap0 | grep 'group default'")
        control = f"wpa_cli -p /run/wpa_supplicant/control -i {station}"
        namespace = 'test /proc/$(systemctl show --property=MainPID --value wpa_supplicant)/ns/net -ef /run/netns/physical'
        invocation = "systemctl show --property=InvocationID --value wpa_supplicant"
        machine.wait_until_succeeds(f"{control} ping | grep PONG", timeout=20)
        machine.succeed(namespace)
        previous = machine.succeed(invocation).strip()

        # A subsequent udev event uses the same mover without a live switch.
        machine.succeed("modprobe -r mac80211_hwsim", "modprobe mac80211_hwsim radios=1")
        machine.wait_until_succeeds(f"ip -n physical -o link show dev {station} | grep 'group 4271'", timeout=20)
        machine.wait_until_succeeds(f'{control} ping | grep PONG && test "$({invocation})" != {previous}', timeout=20)
        machine.succeed(namespace)
      '';
    };
  };
}
