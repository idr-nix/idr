top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks = {
      automatic-disk-unlock = pkgs.testers.runNixOSTest ({nodes, ...}: let
        fixtures = ./fixtures/disk-unlock;
        clientId = "123456abcdef";
        serverMember = "server-abcdef123456";
        blockedMember = "other-abcdef123457";
        serverKey = "/etc/ssh/ssh_host_ed25519_key";
        team = {
          # The second endpoint drops notifications throughout the boot.
          ${blockedMember} = team.${serverMember} // {port = 64996;};
          ${serverMember} = {
            system = true;
            groups = ["unlock-server"];
            hostname = nodes.server.networking.primaryIPAddress;
            port = 64997;
            sshPublicKey = lib.fileContents (fixtures + /server-key.pub);
            agePublicKey = lib.fileContents (fixtures + /server-age.pub);
          };
        };
        unlockModule =
          lib.modules.importApply ../nixos-module.nix
          (top // {idr-lib = top.idr-lib // {inherit team;};});
        # The server consumes these public deploy-rs profile fields; no local
        # QEMU process or runner participates in this production unlock flow.
        clientNode = {
          hostname = nodes.client.networking.primaryIPAddress;
          profiles.system.path.idr = {
            qemuProcess = null;
            globalSshOpts = [];
            meta = {
              machine = "client";
              machineId = clientId;
              initrdPort = 2222;
              initrdHostPublicKey = lib.fileContents (fixtures + /client-initrd-key.pub);
              disko.preFormatFiles."/disk-key.txt" = {
                sopsFile = fixtures + /disk-key.enc.json;
                key = "disk_key";
              };
            };
          };
        };
      in {
        imports = [
          (lib.modules.importApply ../../testing/arm-image-builder.nix {})
          top.self.modules.nixosTest.disk-storage
        ];
        name = "automatic-disk-unlock";
        globalTimeout = 15 * 60;
        defaults = {pkgs, ...}: {
          imports = [unlockModule top.self.modules.nixos.sops];
          # This direct service test supplies the machine ID normally declared
          # by the base preset, without enabling unrelated base services.
          options.idr.preset.base.id = lib.mkOption {
            type = lib.types.str;
            default = clientId;
          };
          config = {
            idr.disk-unlock.client.enable = lib.mkDefault false;
            networking.useDHCP = false;
            environment.systemPackages = [pkgs.netcat];
            virtualisation = {
              cores = 2;
              memorySize = 2048;
            };
          };
        };

        nodes.server = {
          imports = [top.self.modules.nixos.telemetry];
          idr.network.physical.enable = true;
          services.openssh = {
            enable = true;
            hostKeys = [
              {
                path = serverKey;
                type = "ed25519";
              }
            ];
          };
          environment.etc."ssh/ssh_host_ed25519_key" = {
            source = fixtures + /server-key;
            mode = "0600";
          };
          sops = {
            useSystemdActivation = true;
            age.sshKeyPaths = [serverKey];
            gnupg.sshKeyPaths = [];
          };
          idr.disk-unlock.server = {
            enable = true;
            member = serverMember;
            sources = [nodes.client.networking.primaryIPAddress];
            nodes = [
              clientNode
              (lib.recursiveUpdate clientNode {
                profiles.system.path.idr = {
                  qemuProcess = "vm-client";
                  meta.machine = "vm-client";
                };
              })
              (lib.recursiveUpdate clientNode {
                profiles.system.path.idr.meta = {
                  machine = "no-initrd-ssh";
                  initrdHostPublicKey = null;
                };
              })
            ];
          };
        };

        nodes.client = {pkgs, ...}: {
          virtualisation = {
            emptyDiskImages = [512];
            useBootLoader = true;
            useEFIBoot = true;
            mountHostNixStore = true;
          };
          boot.loader.systemd-boot.enable = true;
          environment.etc."ssh/initrd_host_ed25519_key" = {
            source = fixtures + /client-initrd-key;
            mode = "0600";
          };
          services.openssh = {
            enable = true;
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
            };
          };
          specialisation.encrypted.configuration = {
            idr.network.physical.enable = true;
            idr.disk-unlock.client.enable = true;
            testing.initrdBackdoor = true;
            boot.initrd = {
              systemd.extraBin = {
                ip = "${pkgs.iproute2}/bin/ip";
                ss = "${pkgs.iproute2}/bin/ss";
              };
              luks.devices = lib.mkVMOverride {
                cryptroot.device = "/dev/vdb";
              };
              network.ssh = {
                port = 2222;
                hostKeys = ["/etc/ssh/initrd_host_ed25519_key"];
              };
              systemd.network.networks."10-test-network" = {
                matchConfig.Name = "eth1";
                address = ["${nodes.client.networking.primaryIPAddress}/24"];
              };
            };
            virtualisation.rootDevice = "/dev/mapper/cryptroot";
            systemd.services.prepare-encrypted-root.enable = false;
          };

          # Prepare a fresh encrypted root and its boot entry declaratively.
          # No passphrase file or alternate unlock method goes into its initrd.
          systemd.services.prepare-encrypted-root = {
            wantedBy = ["multi-user.target"];
            after = ["local-fs.target"];
            path = [pkgs.cryptsetup pkgs.e2fsprogs pkgs.util-linux pkgs.systemd];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              printf %s public-idr-disk-unlock-test-passphrase | cryptsetup luksFormat -q --iter-time=1 --key-file - /dev/vdb
              printf %s public-idr-disk-unlock-test-passphrase | cryptsetup luksOpen --key-file - /dev/vdb cryptroot
              mkfs.ext4 -q /dev/mapper/cryptroot
              mkdir -p /mnt/encrypted-root
              mount /dev/mapper/cryptroot /mnt/encrypted-root
              printf 'persisted on the encrypted root\n' > /mnt/encrypted-root/unlock-test-marker
              umount /mnt/encrypted-root
              cryptsetup close cryptroot
              /run/current-system/specialisation/encrypted/bin/switch-to-configuration boot
            '';
          };
        };

        testScript = assert nodes.server.system.services."idr-disk-unlock-64997@".idr.network.join == "disk-unlock";
        assert builtins.elem "sops-install-secrets.service" nodes.server.systemd.services."idr-disk-unlock-64997@".requisite;
        assert nodes.server.idr.telemetry.helperUnits."idr-disk-unlock-64997@" == ["idr-disk-unlock-64997.socket"]; ''
          from datetime import timedelta

          start_all()
          server.wait_for_unit("idr-disk-unlock.socket")
          server.succeed("ip netns exec idr-disk-unlock ss -lnt | grep ':64997 '")
          server.fail("ip netns exec physical ss -lnt | grep ':64997 '")
          server.succeed("systemctl cat idr-disk-unlock-64997@.service | grep -F NetworkNamespacePath=/run/idr-network/namespaces/disk-unlock/namespace")
          server.wait_for_unit("sops-install-secrets.service")
          client.wait_for_unit("prepare-encrypted-root.service")

          with subtest("the notification port rejects an unlisted source address"):
              client.succeed("ip address add 192.168.1.42/24 dev eth1")
              probe = "nc -z -w 2 -s 192.168.1.42 ${team.${serverMember}.hostname}"
              client.succeed(f"{probe} 22")
              client.fail(f"{probe} ${toString team.${serverMember}.port}")

          with subtest("only production targets with SSH-unlock metadata receive disk keys"):
              for target in ["vm-client", "no-initrd-ssh"]:
                  server.fail(f"test -e /run/secrets/idr-disk-unlock-{target}-${clientId}")

          with subtest("an attempt before the link comes up is retryable"):
              server.succeed("systemctl stop idr-disk-unlock.socket")
              client.shutdown()
              client.start()
              client.block()
              client.wait_until_succeeds("test -f /run/systemd/ask-password/ask.*")
              request = "idr-request-disk-unlock-${serverMember}.service"
              client.wait_until_succeeds(f'test "$(systemctl show {request} -p ExecMainStatus --value)" = 1', timeout=timedelta(seconds=15))
              client.succeed(f'test "$(systemctl show {request} -p Result --value)" = success')

          with subtest("link recovery starts both requests and a blocked one can be cancelled"):
              client.unblock()
              blocked = "idr-request-disk-unlock-${blockedMember}.service"
              client.wait_until_succeeds(
                  'test -n "$(ss -Hnt state syn-sent dport = :${toString team.${blockedMember}.port})"',
                  timeout=timedelta(seconds=15),
              )
              client.succeed(
                  f"systemctl --no-ask-password --quiet stop {blocked}",
                  f'test "$(systemctl show {blocked} -p Result --value)" = success',
              )
              server.wait_until_succeeds("ip netns exec physical nc -z -w 2 client 2222", timeout=timedelta(seconds=90))
              server.succeed("ip netns exec idr-disk-unlock nc -z -w 2 ${clientNode.hostname} 2222")
              server.fail("ip netns exec physical nc -z -w 2 client 22")

          with subtest("restoring the route triggers a request before the periodic retry"):
              finished = f"systemctl show {request} -p InactiveEnterTimestampMonotonic --value"
              previous = client.succeed(finished).strip()
              client.succeed("ip route add unreachable ${team.${serverMember}.hostname}")
              client.fail("ip route get ${team.${serverMember}.hostname}")
              client.wait_until_succeeds(f'test "$({finished})" -gt {previous}', timeout=timedelta(seconds=15))
              server.succeed("systemctl start idr-disk-unlock.socket")
              client.succeed("ip route del unreachable ${team.${serverMember}.hostname}")
              sent = "journalctl -u 'idr-disk-unlock-*@*' --no-pager | grep -F 'Sent disk key to client-${clientId}.'"
              server.wait_until_succeeds(sent, timeout=timedelta(seconds=15))

          with subtest("the client stops requesting keys and leaves no failed units after switch-root"):
              client.wait_for_unit("initrd.target")
              client.succeed("ip route add blackhole 192.0.2.0/24")
              client.switch_root()
              client.wait_for_unit("multi-user.target")
              assert client.succeed("findmnt -n -o SOURCE /").strip() == "/dev/mapper/cryptroot"
              assert client.succeed("cat /unlock-test-marker").strip() == "persisted on the encrypted root"
              assert not client.succeed("systemctl list-units --failed --no-legend 'idr-request-disk-unlock-*'").strip()
              assert len(server.succeed(sent).splitlines()) == 1

          with subtest("the unlock identity does not grant ordinary root SSH access"):
              client.wait_for_unit("sshd.socket")
              server.fail("ip netns exec idr-disk-unlock nc -z -w 2 ${clientNode.hostname} 22")
              client.succeed("ip -n physical link show eth1")
              client.fail("ip link show eth1")
              status, output = server.execute(
                  "ip netns exec physical ssh -F /dev/null -i ${serverKey} -o BatchMode=yes -o IdentitiesOnly=yes "
                  "-o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 root@client true 2>&1"
              )
              assert status == 255 and "Permission denied (publickey" in output, output
        '';
      });
    };
  };
}
