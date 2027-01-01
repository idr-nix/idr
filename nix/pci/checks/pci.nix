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
    # Fails unless it runs in the sandbox of the assignment services.
    confined = pkgs.writers.writePython3 "confined" {} ''
      import os
      import socket

      assert not os.path.samefile("/proc/self/ns/net", "/proc/1/ns/net")
      socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM).close()
      for family in (socket.AF_INET, socket.AF_INET6, socket.AF_NETLINK):
          try:
              socket.socket(family, socket.SOCK_DGRAM)
          except OSError:
              continue
          raise SystemExit(f"Can create a socket of {family!r}")
      for path, read_only in (
          ("/run", True),
          ("/run/idr-pci", False),
          ("/run/systemd/system", False),
      ):
          flags = os.statvfs(path).f_flag
          assert bool(flags & os.ST_RDONLY) == read_only, path
    '';
    refuses = part: lib.any (a: !a.assertion && lib.hasInfix part a.message) invalid.assertions;
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.pci = assert refuses "each PCI address only once";
      assert refuses "idr.pci.devices.gpu";
      assert refuses "idr.pci of second-child";
        pkgs.testers.runNixOSTest {
          name = "pci";
          # Without a collector.
          nodes.local = {
            imports = modules ++ [top.self.modules.nixos.telemetry];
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
            # The moved assignments without their VFIO devices.
            vfio = !(active "host-only");
            moved = active "moved" || !vfio;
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
              # Passes only in the host's network and with the host's /tmp,
              # neither of which the assignment services have.
              idr.drain.check =
                lib.optionals (name == "west" && active "moved")
                ["${pkgs.coreutils}/bin/test" "/proc/self/ns/net" "-ef" "/proc/1/ns/net" "-a" "-f" "/tmp/west-drained"];
              systemd.service.serviceConfig.ExecStartPre =
                lib.optional (name == primary && vfio && !(active "retired"))
                (pkgs.writers.writeNu "open-vfio" ''
                  let nodes = glob /dev/vfio/[0-9]*
                  if ($nodes | length) != 1 {error make {msg: "Expected one VFIO group"}}
                  ^${pkgs.coreutils}/bin/dd $"if=($nodes | first)" count=0 status=none
                '');
              idr.pci.devices = lib.optionalAttrs (!(active "retired")) (
                if name == primary
                then {card = {};} // lib.optionalAttrs vfio {first = {};}
                else lib.optionalAttrs vfio {second = {};}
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
            imports = modules ++ [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;}) ../alert-tests.nix];
            # An operator's definition.
            idr.telemetry = lib.mkIf (active "wrong") {
              sources.pci.alerts.idr-pci.rules.IdrPciReconciliationFailed.annotations.summary = "Overridden";
            };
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
            idr.pci.devices = lib.optionalAttrs (!(active "retired")) (lib.filterAttrs (_: device: vfio || !(device ? driver)) {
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
            });
            specialisation = lib.genAttrs ["moved" "host-only" "retired" "wrong"] (name: {
              configuration.networking.hostName = lib.mkForce name;
            });
          };
          testScript = {nodes, ...}: let
            inherit (nodes) machine;
            sourcesOf = machine: machine.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
            inherit ((sourcesOf machine).pci) alerts;
            inherit (alerts.idr-pci.group) rules;
            special = name: machine.specialisation.${name}.configuration;
            retired = special "retired";
          in
            assert promql.tested "pci" {idr.telemetry = machine.idr.telemetry.sources.pci;} alerts;
            assert lib.assertMsg (map (rule: rule.alert) rules == ["IdrPciDeviceUnavailable" "IdrPciReconciliationFailed"]) "PCI assignments must have these alerts only, and none on the age of their metrics.";
            assert lib.assertMsg (!lib.any (rule: lib.any (key: lib.hasInfix key rule.expr) (lib.attrNames machine.idr.pci.devices)) rules) "Rulers merge the group of every machine, so its expressions must not name devices.";
            assert lib.assertMsg (lib.any (rule: rule.annotations.summary == "Overridden") (sourcesOf (special "wrong")).pci.alerts.idr-pci.group.rules) "An operator's definitions must replace the defaults.";
            assert lib.assertMsg (nodes.local.idr.telemetry.sources.pci.alerts == {}) "Without a collector, PCI assignments must have no alerts.";
            assert lib.assertMsg (!(sourcesOf retired ? pci) && !(retired.environment.etc ? "idr-pci.json") && !lib.any (lib.hasPrefix "idr-pci") (lib.concatMap lib.attrNames [retired.systemd.services retired.systemd.timers retired.systemd.paths])) "Without PCI assignments, a machine must have no source or units for them."; ''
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

              def issue(device, owner, driver, reason):
                  return f'idr_pci_device_issue{{device="{device}",owner="{owner}",driver="{driver}",reason="{reason}"}} 1'

              # What the alerts read: the result and exactly these issues, by device.
              def reports(success, *issues, file="/run/idr-pci/devices.prom"):
                  expected = "\n".join([f"idr_pci_reconciliation_success {success}", *issues])
                  machine.wait_until_succeeds(f"test \"$(grep -E '^idr_pci_(reconciliation_success|device_issue)' {file})\" = '{expected}'", timeout=60)

              collected = "/run/idr-telemetry/files/pci/devices.prom"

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
              reports(1)
              with subtest("the assignment services run with limited privileges"):
                  services = [f"idr-pci-{name}.service" for name in ("apply", "reconcile", "retire")]
                  scores = get(f"systemd-analyze security --no-pager --threshold=30 {' '.join(services)}")
                  print([line for line in scores.splitlines() if "exposure level" in line])
                  for service in services:
                      assert get(f"systemctl show -P NoNewPrivileges {service}") == "yes", service
                      assert get(f"systemctl show -P ProtectSystem {service}") == "strict", service
                      assert get(f"systemctl show -P PrivateNetwork {service}") == "yes", service
                      assert get(f"systemctl show -P RestrictAddressFamilies {service}") == "AF_UNIX", service
                      capabilities = set(get(f"systemctl show -P CapabilityBoundingSet {service}").split())
                      # Finds the open devices of other users' processes.
                      assert "cap_sys_ptrace" in capabilities, service
                      assert not capabilities & {"cap_net_admin", "cap_sys_rawio", "cap_sys_boot"}, service
                  dropin = "/run/systemd/system/idr-pci-reconcile.service.d"
                  get(f"mkdir {dropin} && printf '[Service]\\nExecStartPre=${confined}\\n' > {dropin}/confined.conf && systemctl daemon-reload")
                  get("systemctl start idr-pci-reconcile.service")
                  # The start could have joined a pass from before the drop-in.
                  probe = get("systemctl show -P ExecStartPre idr-pci-reconcile.service")
                  assert "code=exited ; status=0" in probe, probe
                  get(f"rm -r {dropin} && systemctl daemon-reload")
              with subtest("a runtime can create its own VFIO nodes only for assigned devices"):
                  create_node("west", second, True)
                  create_node("west", "vfio", True)
                  create_node("west", first, False)
              get("systemctl is-active idr-pci-reconcile.path")
              machine.fail("systemctl is-active idr-pci-retry.timer")
              with subtest("a reconciliation that systemd times out reports failure until the next pass"):
                  get(f"mkdir {dropin} && printf '[Service]\\nTimeoutStartSec=1\\nExecStartPre=${pkgs.coreutils}/bin/sleep infinity\\n' > {dropin}/hang.conf && systemctl daemon-reload")
                  machine.fail("systemctl start idr-pci-reconcile.service")
                  result = get("systemctl show idr-pci-reconcile.service -p Result --value")
                  assert result == "timeout", result
                  reports(0)
                  get(f"rm -r {dropin} && systemctl daemon-reload && systemctl start idr-pci-reconcile.service")
                  reports(1)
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
                  reports(0)
                  machine.fail("test -e /run/idr-pci/ready/east")
                  get("test -e /run/idr-pci/ready/native")
                  assert pid("east") == before
                  get("systemctl stop east.service east-linked.service east-base.service")
                  machine.fail("systemctl start east.service")
                  get("systemctl start idr-pci-reconcile.service")
                  reports(1)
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
                  get("touch /tmp/west-drained && /run/booted-system/specialisation/moved/bin/switch-to-configuration test")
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
                  reports(1)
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
                  # Optional devices without a consumer: another device than declared, one
                  # that its host driver holds, one that shares its IOMMU group with
                  # functions not reserved for VFIO, and a host device without its node,
                  # which is no issue.
                  held = get("for d in /sys/bus/pci/drivers/virtio-pci/0000:*; do if test $(ls $d/iommu_group/devices | wc -l) = 1; then basename $d; break; fi; done")
                  assert held, "Expected a virtio device alone in its IOMMU group"
                  plan(
                      '.state.switched += {required: false, vendorId: "ffff"}'
                      f' | .state.held = .state.switched + {{address: "{held}", vendorId: null, deviceId: null}}'
                      ' | .state.partial = .state.held + {address: "0000:00:1f.2"}'
                      ' | .state.quiet = .state.held + {driver: "Host", address: "0000:00:1f.0", deviceNodes: {"/dev/idr-late": "rw"}}'
                  )
                  get("systemctl start idr-pci-reconcile.service")
                  reports(
                      0,
                      issue("held", "(unclaimed)", "vfio-pci", "driver"),
                      issue("partial", "(unclaimed)", "vfio-pci", "incomplete"),
                      issue("switched", "(unclaimed)", "vfio-pci", "identity"),
                  )
                  # The other metrics keep the empty owner.
                  get("grep -F 'idr_pci_device_ready{device=\"held\",owner=\"\",driver=\"vfio-pci\"} 0' /run/idr-pci/devices.prom")
                  plan('del(.state.network) | .state.render.deviceNodes."/dev/idr-late" = "rw"')
                  machine.fail("systemctl start idr-pci-reconcile.service")
                  # The failed pass has not inspected the devices of the one before.
                  reports(0)
                  assert "/dev/idr-render" in get("systemctl show encoder.service -p DeviceAllow")
                  plan('.state.late = .state.render + {required: true, address: "0000:00:1f.0", gid: .state.board.gid, deviceNodes: {"/dev/idr-late": "rw"}}')
                  machine.fail("systemctl start idr-pci-reconcile.service")
                  reports(0, issue("late", "system-media", "host", "incomplete"))
                  get("mknod -m 600 /dev/idr-late c 4 45 && systemctl start idr-pci-reconcile.service")
                  reports(1)
                  late = get("getfacl -n /dev/idr-late | grep -oP '^group:\\K[0-9]+'")
                  machine.wait_until_succeeds(f"grep '^Groups:.*\\b{late}\\b' /proc/$(systemctl show encoder.service -p MainPID --value)/status")
                  get("ln -sfn /etc/static/idr-pci.json /etc/idr-pci.json && systemctl start idr-pci-reconcile.service")
                  encoder_holds("control", "extra", "render")
              with subtest("a required device stops and then restores its consumer"):
                  before = pid("west")
                  # With an optional device, whose absence is no issue.
                  get("rm /tmp/west-drained && for slot in 16 17; do echo 1 > /sys/bus/pci/devices/0000:00:$slot.0/remove; done")
                  # Its drain check fails: the pass ends before it stops the
                  # consumer or reports the missing device.
                  reports(0)
                  get("systemctl is-active west.service")
                  assert pid("west") == before
                  # A new event, as a pass that is still running may have failed the check.
                  get("touch /tmp/west-drained && echo change > /sys/bus/pci/devices/0000:00:00.0/uevent")
                  reports(0, issue("first", "west", "vfio-pci", "missing"))
                  machine.wait_until_succeeds("systemctl is-active idr-pci-retry.timer")
                  machine.wait_until_succeeds("test $(systemctl show -p MainPID --value west.service) = 0")
                  missing(2)
                  for file in ["/run/idr-pci/devices.prom", collected]:
                      reports(0, issue("first", "west", "vfio-pci", "missing"), file=file)
                  machine.fail("systemctl start west.service")
                  get("echo 1 > /sys/bus/pci/rescan")
                  machine.wait_until_fails("systemctl is-active idr-pci-retry.timer")
                  reports(1)
                  check("west", group(16), group(17))
                  check("west-linked", group(16), group(17))
                  assert pid("west") != before
                  machine.fail("systemctl is-active west-manual.service")
                  get("systemctl start west-manual.service")
                  check("west-manual", group(16), group(17))
                  get("systemctl stop west-manual.service")
              with subtest("dropping every VFIO device returns them to the host and keeps host assignments"):
                  get("/run/booted-system/specialisation/host-only/bin/switch-to-configuration test")
                  network = "/sys/bus/pci/devices/0000:00:18.0/driver"
                  assert get(f"basename $(readlink {network})") == "e1000"
                  for slot in [16, 17]:
                      machine.fail(f"test -e /sys/bus/pci/devices/0000:00:{slot}.0/driver")
                  reports(1)
                  machine.wait_for_unit("west.service")
                  encoder_holds("control", "extra", "render")
                  # Instead of the reboot that reserves the function again.
                  get(f"echo 0000:00:18.0 > {network}/unbind")
              with subtest("a consumer that a blocked deployment adds starts on recovery"):
                  message = machine.fail("/run/booted-system/bin/switch-to-configuration test 2>&1")
                  assert f"Device still open by PID {pid('encoder')}" in message, message
                  machine.fail("systemctl is-active north.service")
                  reports(0)
                  machine.fail("systemctl start idr-pci-reconcile.service")
                  get("systemctl stop encoder.service && systemctl start idr-pci-reconcile.service")
                  reports(1)
                  check("north", group(18), group(16))
              with subtest("removing the last device retires access and the override"):
                  get("/run/booted-system/specialisation/retired/bin/switch-to-configuration test")
                  machine.fail("test -e /sys/bus/pci/devices/0000:00:16.0/driver")
                  machine.fail("test -e /run/systemd/system/west.service.d/zz-idr-pci.conf")
                  assert "group:idr-pci-" not in get("getfacl /dev/idr-native")
                  reports(1)
                  machine.fail("grep '^idr_pci_device_' /run/idr-pci/devices.prom")
                  machine.wait_until_fails(f"test -e {collected}", timeout=60)
              with subtest("a local VM runs a service whose devices are all optional"):
                  local.wait_for_unit("optional.service")
                  local.fail("test -e /run/idr-pci/devices.prom")
            '';
        };
    };
}
