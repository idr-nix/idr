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
    # Keeps its device nodes open, opens them again on SIGHUP, and is not
    # ready while /run/hold-start exists.
    holder = pkgs.writers.writePython3 "hold-nodes" {} ''
      import os
      import signal
      import socket
      import sys
      import time

      held = []


      def reopen(*_):
          while held:
              os.close(held.pop())
          for path in sys.argv[1:]:
              try:
                  held.append(os.open(path, os.O_RDWR | os.O_NOCTTY))
              except OSError as error:
                  print(error, flush=True)


      signal.signal(signal.SIGHUP, reopen)
      reopen()
      while os.path.exists("/run/hold-start"):
          time.sleep(0.1)
      with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as ready:
          ready.connect(os.environ["NOTIFY_SOCKET"])
          ready.send(b"READY=1")
      while True:
          signal.pause()
    '';
    refuses = part: lib.any (a: !a.assertion && lib.hasInfix part a.message) invalid.assertions;
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.pci = assert refuses "each PCI address only once";
      assert refuses "idr.pci.devices.gpu";
      assert refuses "idr.pci of second-child";
        pkgs.testers.runNixOSTest {
          name = "pci";
          nodes.local = {
            imports = modules;
            virtualisation.credentials."idr.workspace-id".text = "abcdef01";
            idr.pci.devices.absent = {
              address = "0000:00:1d.0";
              driver = "vfio-pci";
              required = false;
            };
            system.services.optional = {
              process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
              idr.pci.devices.absent = {};
            };
          };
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
              idr.pci.units = ["manual" "linked" "base"];
              idr.pci.vfioMknod = name == "west" && name == other;
              systemd.service.requires = ["${name}-linked.service"];
              systemd.service.after = ["${name}-linked.service"];
              systemd.services.linked = {
                requires = ["${name}-base.service"];
                after = ["${name}-base.service"];
                serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
              };
              systemd.services.base.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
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
              idr.pci.devices = lib.optionalAttrs (!(active "retired")) (
                if name == primary
                then {
                  first = {};
                  card = {};
                }
                else {second = {};}
              );
            };
            shared = {
              idr.slice = {
                enable = true;
                name = "system-media";
              };
              idr.pci.scope = "slice";
            };
          in {
            imports = modules;
            virtualisation.qemu.options = [
              "-machine q35,kernel-irqchip=split"
              "-device intel-iommu,intremap=on"
              "-device edu,addr=15.0"
              "-device edu,addr=16.0"
              "-device edu,addr=17.0"
              "-device e1000,addr=18.0"
              # The ports of this switch have no ACS and share a group with the endpoint.
              "-device pcie-root-port,id=root-port,chassis=1,addr=1c.0"
              "-device x3130-upstream,id=upstream,bus=root-port"
              "-device xio3130-downstream,id=downstream,bus=upstream,chassis=2,slot=1"
              "-device edu,bus=downstream"
            ];
            boot.kernelParams = ["intel_iommu=on"];
            # The initrd loads the driver of a reserved device.
            boot.initrd.kernelModules = ["e1000"];
            programs.fuse.enable = true;
            environment.systemPackages = [pkgs.acl];
            systemd.tmpfiles.rules = [
              "c /dev/idr-native 0600 root root - 1:7"
              "L /dev/by-slot-0000:00:00.0 - - - - /dev/idr-native"
              "c /dev/idr-render 0600 root root - 4:40"
              "c /dev/idr-control 0600 root root - 4:41"
              "c /dev/idr-extra 0600 root root - 4:42"
              "d /run/fuse/source 0755 nobody nogroup"
              "f /run/fuse/source/file 0644 nobody nogroup"
              "d /run/fuse/mount 0755 nobody nogroup"
            ];
            system.services =
              {
                encoder = {
                  imports = [shared];
                  process.argv = ["${holder}" "/dev/idr-render" "/dev/idr-control" "/dev/idr-extra"];
                  systemd.service.serviceConfig = {
                    Type = "notify";
                    DynamicUser = true;
                    DevicePolicy = "closed";
                    ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
                  };
                  idr.pci.devices = lib.optionalAttrs (!(active "retired")) {render = {};};
                };
                native = {
                  imports = [top.self.modules.service.preset shared];
                  process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
                  systemd.service.requires = lib.optional (config.specialisation != {}) "east.service";
                  systemd.service.after = lib.optional (config.specialisation != {}) "east.service";
                  idr.pci.devices = lib.optionalAttrs (!(active "retired")) {
                    board = {
                      address = "0000:00:00.0";
                      deviceNodes."/dev/by-slot-0000:00:00.0" = "r";
                      # Stays with native when encoder loses it.
                      deviceNodes."/dev/idr-extra" = "rw";
                      managePermissions = true;
                    };
                  };
                  systemd.service.serviceConfig.ExecStartPre = lib.optional (!(active "retired")) "${pkgs.coreutils}/bin/head -c1 /dev/by-slot-0000:00:00.0";
                };
                east = worker "east";
                west = worker "west";
              }
              // lib.optionalAttrs (config.specialisation != {}) {
                north = {
                  imports = [top.self.modules.service.preset];
                  process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
                  idr.pci.devices.network = {};
                };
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
              network = {
                address = "0000:00:18.0";
                driver = "vfio-pci";
              };
              switched = {
                address = "0000:03:00.0";
                driver = "vfio-pci";
              };
              card = {
                address = "0000:00:1f.3";
                deviceNodes."/dev/idr-control" = "rw";
              };
              render = {
                address = "0000:00:15.0";
                deviceNodes =
                  {
                    "/dev/idr-render" = "rw";
                    "/dev/idr-control" = "rw";
                  }
                  // lib.optionalAttrs moved {"/dev/idr-extra" = "rw";};
                managePermissions = true;
                required = false;
                onChange = "reload";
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

            def create_node(unit, group, permitted):
                path = f"/dev/vfio/{group}"
                major, minor = (int(n, 16) for n in get(f"stat -c '%t %T' {path}").split())
                command = f"systemd-run -q --wait --pipe --slice=system-{unit}.slice ${pkgs.coreutils}/bin/mknod /run/guest-node c {major} {minor}"
                if permitted:
                    get(command)
                    get(f"test -c /run/guest-node && ! test /run/guest-node -ef {path}")
                    get("rm /run/guest-node")
                else:
                    machine.fail(command)

            def check(unit, assigned, hidden):
                machine.wait_for_unit(unit + ".service")
                root = f"/proc/{pid(unit)}/root/dev/vfio"
                get(f"test -c {root}/{assigned}")
                machine.fail(f"test -e {root}/{hidden}")
                get(f"grep -qw $(stat -c %g /dev/vfio/{assigned}) /proc/{pid(unit)}/status")
                get(f"test $(stat -c %a /dev/vfio/{assigned}) = 660")

            def encoder_holds(*names):
                nodes = " ".join(f"/dev/idr-{name}" for name in names)
                fds = "/proc/$(systemctl show encoder.service -p MainPID --value)/fd"
                machine.wait_until_succeeds(f"test \"$(find {fds} -lname '/dev/idr-*' -printf '%l\\n' | sort | xargs)\" = '{nodes}'")

            def missing(count):
                machine.wait_until_succeeds(f"test $(grep -c '^idr_pci_device_ready.* 0$' /run/idr-pci/devices.prom) = {count}")

            start_all()
            machine.wait_for_unit("multi-user.target")
            machine.wait_for_unit("native.service")
            assert "group:idr-pci-" in get("getfacl /dev/idr-native")
            first, second = group(16), group(17)
            assert first != second
            check("east", first, second)
            check("west", second, first)
            assert first in get("systemctl show east.service -p DeviceAllow")
            assert second in get("systemctl show system-west.slice -p DeviceAllow")
            for address in ["0000:00:18.0", "0000:03:00.0"]:
                assert get(f"basename $(readlink /sys/bus/pci/devices/{address}/driver)") == "vfio-pci"
            machine.wait_for_unit("encoder.service")
            encoder_holds("control", "render")
            with subtest("a runtime can create its own VFIO nodes only for assigned devices"):
                create_node("west", second, True)
                create_node("west", "vfio", True)
                create_node("west", first, False)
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
                get("systemctl stop east.service east-linked.service east-base.service")
                machine.fail("systemctl start east.service")
                get("systemctl start idr-pci-reconcile.service")
                check("east", first, second)
                check("east-linked", first, second)
                machine.wait_for_unit("native.service")
                machine.fail("systemctl is-active east-manual.service")
            with subtest("live transfer replaces groups and private device mounts"):
                before = pid("east")
                encoder = pid("encoder")
                get("systemd-run --unit=mount --uid=nobody -E PATH=/run/wrappers/bin ${lib.getExe pkgs.bindfs} --no-allow-other -f /run/fuse/source /run/fuse/mount")
                machine.wait_until_succeeds("grep /run/fuse/mount /proc/mounts")
                get("systemd-run --unit=reader --uid=nobody ${pkgs.coreutils}/bin/tail -f /run/fuse/mount/file")
                machine.wait_until_succeeds(f"readlink /proc/{pid('reader')}/fd/* | grep /run/fuse/mount/file")
                machine.fail(f"stat -L /proc/{pid('reader')}/fd/*")
                get("/run/booted-system/specialisation/moved/bin/switch-to-configuration test")
                machine.wait_until_fails(f"test $(systemctl show -p MainPID --value east.service) = {before}")
                check("west", first, second)
                check("east", second, first)
                create_node("east", second, False)
                encoder_holds("control", "extra", "render")
                assert pid("encoder") == encoder
                get("systemctl is-active reader.service")
            with subtest("optional device loss and recovery"):
                before = pid("east")
                get("for slot in 15 17; do echo 1 > /sys/bus/pci/devices/0000:00:$slot.0/remove; done")
                missing(2)
                machine.wait_until_succeeds("systemctl is-active idr-pci-retry.timer")
                machine.wait_for_unit("east.service")
                assert pid("east") == before
                assert pid("encoder") == encoder
                get("rm /dev/idr-render && mknod -m 600 /dev/idr-render c 4 43")
                get("echo 1 > /sys/bus/pci/rescan")
                missing(0)
                machine.wait_until_fails("systemctl is-active idr-pci-retry.timer")
                machine.wait_until_succeeds("grep -q '^idr_pci_reconciliation_success 1' /run/idr-pci/devices.prom")
                machine.wait_until_succeeds("test -e /proc/$(systemctl show -p MainPID --value east.service)/root/dev/vfio/$(basename $(readlink /sys/bus/pci/devices/0000:00:17.0/iommu_group))")
                check("east", group(17), first)
                encoder_holds("control", "extra", "render")
                assert pid("encoder") == encoder
            with subtest("a consumer that is still starting gets a replaced device"):
                get("systemctl stop encoder.service && touch /run/hold-start && systemctl start --no-block encoder.service")
                encoder_holds("control", "extra", "render")
                get("rm /dev/idr-render && mknod -m 600 /dev/idr-render c 4 44")
                get("systemctl start idr-pci-reconcile.service && rm /run/hold-start")
                machine.wait_for_unit("encoder.service")
                encoder_holds("control", "extra", "render")
            with subtest("a change whose node is missing takes effect with the node"):
                def plan(change):
                    get(f"${lib.getExe pkgs.jq} '{change}' /etc/static/idr-pci.json > /run/plan.json && ln -sfn /run/plan.json /etc/idr-pci.json")
                plan('del(.state.network) | .state.render.deviceNodes."/dev/idr-late" = "rw"')
                machine.fail("systemctl start idr-pci-reconcile.service")
                assert "/dev/idr-render" in get("systemctl show encoder.service -p DeviceAllow")
                plan('.state.late = .state.render + {required: true, address: "0000:00:1f.0", gid: .state.board.gid, deviceNodes: {"/dev/idr-late": "rw"}}')
                machine.fail("systemctl start idr-pci-reconcile.service")
                get("mknod -m 600 /dev/idr-late c 4 45 && systemctl start idr-pci-reconcile.service")
                late = get("getfacl -n /dev/idr-late | grep -oP '^group:\\K[0-9]+'")
                machine.wait_until_succeeds(f"grep '^Groups:.*\\b{late}\\b' /proc/$(systemctl show encoder.service -p MainPID --value)/status")
                get("ln -sfn /etc/static/idr-pci.json /etc/idr-pci.json && systemctl start idr-pci-reconcile.service")
                encoder_holds("control", "extra", "render")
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
            with subtest("a consumer that a blocked deployment adds starts on recovery"):
                message = machine.fail("/run/booted-system/bin/switch-to-configuration test 2>&1")
                assert f"Device still open by PID {pid('encoder')}" in message, message
                machine.fail("systemctl is-active north.service")
                get("systemctl stop encoder.service && systemctl start idr-pci-reconcile.service")
                check("north", group(18), group(16))
            with subtest("removing the last device retires access and the override"):
                get("/run/booted-system/specialisation/retired/bin/switch-to-configuration test")
                machine.fail("test -e /sys/bus/pci/devices/0000:00:16.0/driver")
                machine.fail("test -e /run/systemd/system/west.service.d/zz-idr-pci.conf")
                assert "group:idr-pci-" not in get("getfacl /dev/idr-native")
            with subtest("a local VM runs a service whose devices are all optional"):
                local.wait_for_unit("optional.service")
          '';
        };
    };
}
