top: {lib, ...}: {
  perSystem = {
    system,
    pkgs,
    ...
  }: let
    modules = with top.self.modules.nixos; [systemd secrets sops pci];
    claim = name: {
      imports = [top.self.modules.service.preset];
      process.argv = ["/bin/true"];
      idr.pci.devices.${name} = {};
    };
    invalid =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        modules =
          modules
          ++ [
            {
              system.stateVersion = "26.11";
              idr.pci.devices = {
                gpu = {
                  address = "0000:00:01.0";
                  driver = "vfio-pci";
                  bindOnlyDevices = ["0000:00:01.1"];
                };
                audio.address = "0000:00:01.1";
                other = {
                  address = "0000:00:02.0";
                  driver = "vfio-pci";
                };
              };
              system.services = {
                first = claim "gpu";
                second = {
                  imports = [(claim "gpu")];
                  idr.pci.scope = "slice";
                  services.child = claim "other";
                };
              };
            }
          ];
      }).config;
    refuses = part: lib.any (a: !a.assertion && lib.hasInfix part a.message) invalid.assertions;
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.pci = assert refuses "each PCI address only once";
      assert refuses "idr.pci.devices.gpu";
      assert refuses "idr.pci of second-child";
        pkgs.testers.runNixOSTest {
          name = "pci";
          nodes.machine = {config, ...}: let
            active = name: config.specialisation == {} && config.networking.hostName == name;
            moved = active "moved";
            primary =
              if moved
              then "west"
              else "east";
            other =
              if moved
              then "east"
              else "west";
            worker = name: {
              imports = [top.self.modules.service.preset];
              idr.pci.units = ["manual" "linked"];
              systemd.service.requires = ["${name}-linked.service"];
              systemd.service.after = ["${name}-linked.service"];
              systemd.services.linked.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
              systemd.services.manual.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
              idr.pci.scope =
                if name == other
                then "slice"
                else "service";
              process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
              systemd.service.serviceConfig.ExecStartPre =
                lib.optional (name == primary && !(active "retired"))
                (pkgs.writers.writeNu "open-vfio" ''
                  let nodes = glob /dev/vfio/[0-9]*
                  if ($nodes | length) != 1 {error make {msg: "Expected one VFIO group"}}
                  ^${pkgs.coreutils}/bin/dd $"if=($nodes | first)" count=0 status=none
                '');
              idr.pci.devices = lib.optionalAttrs (!(active "retired")) {
                ${
                  if name == primary
                  then "first"
                  else "second"
                } = {};
              };
            };
          in {
            imports = modules;
            virtualisation.qemu.options = [
              "-machine q35,kernel-irqchip=split"
              "-device intel-iommu,intremap=on"
              "-device edu,addr=16.0"
              "-device edu,addr=17.0"
            ];
            boot.kernelParams = ["intel_iommu=on"];
            environment.systemPackages = [pkgs.acl];
            systemd.tmpfiles.rules = [
              "c /dev/idr-native 0600 root root - 1:7"
              "L /dev/by-slot-0000:00:00.0 - - - - /dev/idr-native"
            ];
            system.services = {
              native = {
                imports = [top.self.modules.service.preset];
                process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
                idr.pci.devices = lib.optionalAttrs (!(active "retired")) {
                  board = {
                    address = "0000:00:00.0";
                    deviceNodes."/dev/by-slot-0000:00:00.0" = "r";
                    managePermissions = true;
                  };
                };
                systemd.service.serviceConfig.ExecStartPre = lib.optional (!(active "retired")) "${pkgs.coreutils}/bin/head -c1 /dev/by-slot-0000:00:00.0";
              };
              east = worker "east";
              west = worker "west";
            };
            idr.pci.devices = lib.optionalAttrs (!(active "retired")) {
              first = {
                address = "0000:00:16.0";
                driver = "vfio-pci";
                vendorId =
                  if active "wrong"
                  then "ffff"
                  else "1234";
                onLoss = "stop";
                deviceId = "11e8";
              };
              second = {
                address = "0000:00:17.0";
                driver = "vfio-pci";
                required = false;
              };
            };
            specialisation = lib.genAttrs ["moved" "retired" "wrong"] (name: {
              configuration.networking.hostName = lib.mkForce name;
            });
          };
          testScript = ''
            def get(command):
                return machine.succeed(command).strip()

            def group(slot):
                return get(f"basename $(readlink /sys/bus/pci/devices/0000:00:{slot}.0/iommu_group)")

            def pid(unit):
                return get(f"systemctl show {unit}.service -p MainPID --value")

            def check(unit, assigned, hidden):
                machine.wait_for_unit(unit + ".service")
                root = f"/proc/{pid(unit)}/root/dev/vfio"
                get(f"test -c {root}/{assigned}")
                machine.fail(f"test -e {root}/{hidden}")
                get(f"grep -qw $(stat -c %g /dev/vfio/{assigned}) /proc/{pid(unit)}/status")
                get(f"test $(stat -c %a /dev/vfio/{assigned}) = 660")

            machine.wait_for_unit("multi-user.target")
            machine.wait_for_unit("native.service")
            assert "group:idr-pci-" in get("getfacl /dev/idr-native")
            first, second = group(16), group(17)
            assert first != second
            check("east", first, second)
            check("west", second, first)
            assert first in get("systemctl show east.service -p DeviceAllow")
            assert second in get("systemctl show system-west.slice -p DeviceAllow")
            get("systemctl is-active idr-pci-reconcile.path")
            machine.fail("systemctl is-active idr-pci-retry.timer")
            with subtest("preflight leaves the running consumer in place on an identity mismatch"):
                before = pid("east")
                message = machine.fail("/run/booted-system/specialisation/wrong/bin/switch-to-configuration test 2>&1")
                assert "unexpected vendor or device ID" in message, message
                assert pid("east") == before
                check("east", first, second)
            with subtest("a busy device blocks new starts until recovery"):
                before = pid("east")
                moved = "/run/booted-system/specialisation/moved"
                message = machine.fail(f"${lib.getExe (pkgs.callPackage ../program {})} apply {moved}/etc/idr-pci.json 9</dev/vfio/{first} 2>&1")
                assert "Device still open" in message, message
                machine.fail("test -e /run/idr-pci/ready/east")
                get("test -e /run/idr-pci/ready/native")
                assert pid("east") == before
                get("systemctl stop east.service")
                machine.fail("systemctl start east.service")
                get("systemctl start idr-pci-reconcile.service")
                check("east", first, second)
                machine.fail("systemctl is-active east-manual.service")
            with subtest("live transfer replaces groups and private device mounts"):
                before = pid("east")
                get("/run/booted-system/specialisation/moved/bin/switch-to-configuration test")
                machine.wait_until_fails(f"test $(systemctl show -p MainPID --value east.service) = {before}")
                check("west", first, second)
                check("east", second, first)
            with subtest("optional device loss and recovery"):
                before = pid("east")
                get("echo 1 > /sys/bus/pci/devices/0000:00:17.0/remove")
                machine.wait_until_succeeds("systemctl is-active idr-pci-retry.timer")
                machine.wait_for_unit("east.service")
                assert pid("east") == before
                get("echo 1 > /sys/bus/pci/rescan")
                machine.wait_until_fails("systemctl is-active idr-pci-retry.timer")
                machine.wait_until_succeeds("grep -q '^idr_pci_reconciliation_success 1' /run/idr-pci/devices.prom")
                machine.wait_until_succeeds("test -e /proc/$(systemctl show -p MainPID --value east.service)/root/dev/vfio/$(basename $(readlink /sys/bus/pci/devices/0000:00:17.0/iommu_group))")
                check("east", group(17), first)
            with subtest("a required device stops and then restores its consumer"):
                before = pid("west")
                get("echo 1 > /sys/bus/pci/devices/0000:00:16.0/remove")
                machine.wait_until_succeeds("systemctl is-active idr-pci-retry.timer")
                machine.wait_until_succeeds("test $(systemctl show -p MainPID --value west.service) = 0")
                machine.fail("systemctl start west.service")
                get("echo 1 > /sys/bus/pci/rescan")
                machine.wait_until_fails("systemctl is-active idr-pci-retry.timer")
                check("west", group(16), group(17))
                check("west-linked", group(16), group(17))
                assert pid("west") != before
                machine.fail("systemctl is-active west-manual.service")
                get("systemctl start west-manual.service")
                check("west-manual", group(16), group(17))
                get("systemctl stop west-manual.service")
            with subtest("removing the last device retires access and the override"):
                get("/run/booted-system/specialisation/retired/bin/switch-to-configuration test")
                machine.fail("test -e /sys/bus/pci/devices/0000:00:16.0/driver")
                machine.fail("test -e /run/systemd/system/west.service.d/zz-idr-pci.conf")
                assert "group:idr-pci-" not in get("getfacl /dev/idr-native")
          '';
        };
    };
}
