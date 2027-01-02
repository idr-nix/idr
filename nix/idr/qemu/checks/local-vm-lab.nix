top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
    # Secrets of each kind that gets a lab value in its own way, in the
    # machine's own file, which the operator cannot decrypt.
    labSecrets = pkgs.writeText "lab-secrets.nix" ''
      top: {config, ...}: let
        s = config.idr.secrets;
      in {
        idr.secrets = {
          service-password = {
            sopsFile = ../secrets.enc.json;
            format = "json";
            generate.password = {};
          };
          provider-token = {
            sopsFile = ../secrets.enc.json;
            format = "json";
            lab.generate.random = {};
          };
          tls = {
            sopsFile = ../secrets.enc.json;
            generate.acme = {
              domains = ["test-machine.example.com"];
              email = "ops@example.invalid";
            };
          };
          tls-chain.certificateOf = s.tls;
        };
        environment.etc."idr-flavour".text =
          if config.idr.lab.enable
          then "lab"
          else "machine";
      }
    '';
  in {
    checks.local-vm-lab = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
      inherit (pkgs.stdenv.hostPlatform) isDarwin;
      example = top.self.nixosConfigurations."example-${system}".config;
      labExample = top.self.idr.lab.nixosConfigurations."example-${system}".config;
      readinessTimeout =
        if isDarwin
        then 3600
        else 1800;
      pollInterval =
        if isDarwin
        then "5"
        else "1";
    in {
      imports = [
        (lib.modules.importApply ../../../testing/fixtures/local-vm-fixture.nix {
          inherit top project system;
          cachedImages = false;
        })
      ];

      idr.test.direnv.offline = true;
      # The lab machine's counterpart of the shell's offline prerequisites,
      # with a secret of its own for the units that only such a machine has.
      # With host keys of its own, the project's lab machine would also
      # rebuild its initrd, whose build inputs no check has without a
      # network: it keeps the example's, and only its disk key is made anew.
      idr.test.storePaths = let
        machine = top.self.idr.lab.nixosConfigurations."example-${system}".extendModules {
          modules = [
            ({config, ...}: {
              idr.secrets.root-password = {
                sopsFile = config.idr.preset.base.defaultSopsFile;
                key = "root_password";
                format = "json";
              };
            })
          ];
        };
        inherit (machine.config.system) build;
      in [build.toplevel build.toplevel.inputDerivation build.diskoImagesScript];
      name = "local-vm-lab";
      globalTimeout = lib.mkForce ((
          if isDarwin
          then 90
          else 45
        )
        * 60);

      defaults = {pkgs, ...}: {
        environment.systemPackages = [pkgs.openssl];
        programs.ssh.extraConfig = ''
          Host lab-*
            StrictHostKeyChecking accept-new
            BatchMode yes
            ConnectTimeout 10
        '';
        systemd.services.idr-test-vm-logs = {
          description = "Forward the image build and boot output of the lab VM";
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.coreutils}/bin/tail -n +1 -F /tmp/lab-vm.log";
        };
      };

      testScript = ''
        import ipaddress
        import json
        import re
        import shlex

        assert "${labExample.idr.qemu.networkPrefix}" != "${example.idr.qemu.networkPrefix}"

        start_all()
        machine.wait_for_unit("idr-project-fixture.service", timeout=600)
        machine.wait_for_unit("systemd-networkd.service")

        project = "cd /root/project && "
        shell = project + "direnv exec . "
        log_file = "/tmp/lab-vm.log"
        machine.succeed("touch " + log_file)
        host_id = machine.succeed("cat /etc/machine-id").strip()[:8]
        secrets = "nix/machine/test-machine/secrets.enc.json"
        lab_secrets = "nix/machine/test-machine/secrets.lab.json"

        def lab_value(field):
            return machine.succeed(
                shell + "sops decrypt --extract " + shlex.quote(json.dumps([field])) + " " + lab_secrets, timeout=120,
            )

        daemon_started = False
        log_started = False
        failed = False
        try:
            with subtest("an operator without access to the machine's secrets gets lab values"):
                # A project from before lab VMs takes IDR from the inputs of its
                # flake's outputs.
                machine.succeed(
                    project + "rm -r .data/machine-host-key && "
                    "sed -i '/^      inputs,$/d' flake.nix && ! grep -q '^      inputs,$' flake.nix && "
                    "git rm -qf nix/machine/test-machine/disk-key.lab.json && "
                    "cp --no-preserve=mode ${labSecrets} nix/machine/test-machine/config/lab-secrets.nix && "
                    "git add flake.nix nix/machine/test-machine/config/lab-secrets.nix && sha256sum " + secrets + " > /tmp/secrets.sha256"
                )
                machine.succeed(project + "direnv allow")
                machine.succeed(shell + "true", timeout=900)
                machine.fail(shell + "sops decrypt --output /dev/null " + secrets, timeout=120)
                machine.succeed(project + "sha256sum --check /tmp/secrets.sha256")
                fields = json.loads(machine.succeed(project + "cat " + lab_secrets))
                for field in ["service-password", "provider-token", "tls_cert", "tls_cert_key", "ssh_host_ed25519_key"]:
                    assert fields[field].startswith("ENC["), field
                assert len(lab_value("service-password")) == 64
                disk_key = json.loads(machine.succeed(project + "cat nix/machine/test-machine/disk-key.lab.json"))
                assert disk_key["disk_key"].startswith("ENC[") and len(disk_key["sops"]["age"]) == 2, disk_key
                assert "idr-lab-root" == fields["tls_acme_server_unencrypted"], fields["tls_acme_server_unencrypted"]

            with subtest("sops alone makes a lab file, which then follows the machine's recipients"):
                extra = "nix/machine/test-machine/extra.lab.json"
                machine.succeed(
                    shell + "bash -ec " + shlex.quote(
                        "echo '{\"token\":\"synthetic\"}' | sops encrypt --filename-override " + extra + " > " + extra
                        + " && git add " + extra + " && idr-rotate-keys --initialize --lab"
                    ), timeout=900,
                )
                recipients = lambda path: sorted(
                    entry["recipient"] for entry in json.loads(machine.succeed(project + "cat " + path))["sops"]["age"]
                )
                assert len(recipients(extra)) == 2 and recipients(extra) == recipients(lab_secrets), recipients(extra)

            with subtest("a file of the project's own with the name of a lab file is not given to everyone"):
                foreign = "nix/machine/test-machine/foreign.lab.json"
                machine.succeed(
                    shell + "bash -ec " + shlex.quote(
                        "ssh-keygen -q -t ed25519 -N \"\" -f /tmp/foreign && echo '{\"token\":\"real\"}' | "
                        "sops --config /dev/null encrypt --age \"$(ssh-to-age -i /tmp/foreign.pub)\" --filename-override " + foreign
                        + " > " + foreign + " && git add " + foreign + " && sha256sum " + foreign + " > /tmp/foreign.sha256"
                    ), timeout=120,
                )
                # The operator could decrypt the file, so its recipients could change.
                output = machine.fail(
                    shell + "bash -ec " + shlex.quote(
                        "SOPS_AGE_KEY=\"$(ssh-to-age -private-key -i /tmp/foreign)\" idr-rotate-keys --initialize --lab 2>&1"
                    ), timeout=900,
                )
                # The message is wrapped and framed.
                message = " ".join(re.sub("[^ -~]+|[|]", " ", output).split())
                assert foreign + " is named as a lab file" in message, output
                machine.succeed(project + "sha256sum --check /tmp/foreign.sha256 && git rm -qf " + foreign)

            with subtest("the lab VM builds its images and boots without the machine's secrets"):
                daemon_started = True
                machine.succeed(shell + "env IDR_QEMU_BUILD_MEMORY=8192 idr -D", timeout=600)
                machine.succeed(shell + "idr process start lab-test-machine", timeout=120)
                log_started = True
                machine.succeed(shell + "bash -ec " + shlex.quote(
                    "nohup idr process logs --tail 100000 -f lab-test-machine > " + log_file
                    + " 2>&1 </dev/null & echo $! > " + log_file + ".pid"
                ), timeout=120)
                readiness = (
                    "idr process get lab-test-machine -o json | "
                    "jq -e 'length == 1 and .[0].is_running and .[0].is_ready == \"Ready\"'"
                )
                machine.succeed(
                    shell + "bash -o pipefail -c " + shlex.quote(
                        "until " + readiness + "; do sleep ${pollInterval}; done"
                    ), timeout=${toString readinessTimeout},
                )
                assert machine.succeed(shell + "ssh lab-test-machine hostname", timeout=120).strip() == "test-machine"
                settings = dict(line.split(" ", 1) for line in machine.succeed(shell + "ssh -G lab-test-machine", timeout=120).splitlines())
                address = ipaddress.IPv6Address(settings["hostname"])
                assert address in ipaddress.IPv6Network("${labExample.idr.qemu.networkPrefix}::/48"), address
                interfaces = json.loads(machine.succeed(
                    shell + "ssh lab-test-machine " + shlex.quote("ip -n physical -j -6 address show"), timeout=120,
                ))
                assert any(ipaddress.IPv6Address(info["local"]) == address
                           for interface in interfaces for info in interface["addr_info"]), interfaces
                machine.succeed("ls /root/project/.data/" + host_id + "/lab-test-machine/qemu/*.qcow2")
                machine.fail("test -e /root/project/.data/" + host_id + "/test-machine")

            with subtest("the lab machine has its lab values, its own configuration and a trusted certificate"):
                guest = lambda command: machine.succeed(shell + "ssh lab-test-machine " + shlex.quote(command), timeout=120)
                assert guest("cat /etc/idr-flavour") == "lab"
                assert guest("cat /run/secrets/service-password") == lab_value("service-password")
                assert guest("cat /run/secrets/provider-token") == lab_value("provider-token")
                chain = machine.succeed(
                    project + "nix --offline eval --raw .#idr.lab.nixosConfigurations.test-machine.config.idr.secrets.tls-chain.path",
                    timeout=600,
                )
                machine.succeed(
                    shell + "bash -ec " + shlex.quote(
                        "ssh lab-test-machine cat /etc/ssl/certs/ca-certificates.crt > /tmp/guest-authorities.pem && "
                        "ssh lab-test-machine cat " + chain + " > /tmp/guest-chain.pem"
                    ), timeout=120,
                )
                machine.succeed(
                    "openssl verify -CAfile /tmp/guest-authorities.pem "
                    "-verify_hostname test-machine.example.com /tmp/guest-chain.pem"
                )

            with subtest("a deployment to the lab machine's node brings a rotated lab key to the lab VM"):
                shadow = lambda: guest("getent shadow root").split(":")[1]
                before = shadow()
                # Only the root password is due: new host keys need another
                # initrd, which no check builds without a network.
                machine.succeed(
                    shell + "sops set " + lab_secrets + " " + shlex.quote('["root_password@_unencrypted"]') + " "
                    + shlex.quote(json.dumps("interval=90day modified_ts=0")), timeout=120,
                )
                machine.succeed(shell + "idr-rotate-keys lab-test-machine", timeout=900)
                rotated = json.loads(machine.succeed(project + "cat " + lab_secrets))["root_password_hash_unencrypted"]
                assert rotated != before, rotated
                machine.succeed(project + "sha256sum --check /tmp/secrets.sha256")
                machine.succeed(
                    project + "echo '_: _: {environment.etc.\"idr-deployed\".text = \"deployed\";}' "
                    "> nix/machine/test-machine/config/deployed.nix && git add nix/machine/test-machine/config/deployed.nix"
                )
                machine.succeed(shell + "idr-copy-extra-files lab-test-machine", timeout=600)
                machine.succeed(shell + "deploy -s .#lab-test-machine -- -L", timeout=900)
                assert guest("cat /etc/idr-deployed") == "deployed"
                assert guest("cat /etc/idr-flavour") == "lab"
                assert shadow() == rotated
        except Exception:
            failed = True
            if daemon_started:
                print(machine.execute(shell + "idr process logs --tail 1000 lab-test-machine", timeout=120))
            raise
        finally:
            try:
                if daemon_started:
                    status, output = machine.execute(
                        "timeout --kill-after=5s 110s bash -c " + shlex.quote(shell + "idr down"),
                        timeout=120,
                    )
                    if failed:
                        print((status, output))
                    else:
                        assert status == 0, output
                        machine.wait_until_succeeds(
                            "if pgrep qemu-system-; then exit 1; else test $? -eq 1; fi",
                            timeout=60,
                        )
            finally:
                if log_started:
                    machine.execute("kill $(cat " + log_file + ".pid)")
                machine.copy_from_machine(log_file)
      '';
    });
  };
}
