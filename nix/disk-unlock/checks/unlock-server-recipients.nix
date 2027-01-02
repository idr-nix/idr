top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
  in {
    checks.unlock-server-recipients = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (pkgs.stdenv.hostPlatform) isLinux;
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
      machineId = top.self.nixosConfigurations."example-${system}".config.idr.preset.base.id;
      editSecret = config.node.pkgs.writeShellScript "add-application-token" ''
        set -eu
        ${lib.getExe config.node.pkgs.jq} --slurpfile application "$HOME/.config/idr/application.json" \
          '. + $application[0]' "$1" > "$1.new"
        mv "$1.new" "$1"
      '';
    in {
      imports =
        (with top.self.modules.nixosTest; [base operator ssh-git])
        ++ [
          (lib.modules.importApply ../../testing/fixtures/operator-project.nix {
            inherit project machineId;
            extraSetup = ''
              ssh-keygen -q -t ed25519 -N "" -f .config/idr/unlock-server-ssh
              ssh-to-age -i .config/idr/unlock-server-ssh -private-key > .config/idr/unlock-server.age
              ssh-to-age < .config/idr/unlock-server-ssh.pub > .config/idr/unlock-server.age.pub
              ssh-keygen -q -t ed25519 -N "" -f .config/idr/lab-unlock-server-ssh
              ssh-to-age -i .config/idr/lab-unlock-server-ssh -private-key > .config/idr/lab-unlock-server.age
              ssh-to-age < .config/idr/lab-unlock-server-ssh.pub > .config/idr/lab-unlock-server.age.pub
              cat >> team/team.toml <<EOF
              ["unlock-server-123456abcdef"]
              system = true
              groups = ["unlock-server"]
              hostname = "192.0.2.40"
              port = 64998
              sshPublicKey = "$(cat .config/idr/unlock-server-ssh.pub)"
              agePublicKey = "$(cat .config/idr/unlock-server.age.pub)"
              lab.sshPublicKey = "$(cat .config/idr/lab-unlock-server-ssh.pub)"
              lab.agePublicKey = "$(cat .config/idr/lab-unlock-server.age.pub)"
              EOF
              printf '{"api_token":"%s"}\n' "$(head -c 32 /dev/urandom | base64)" > .config/idr/application.json
            '';
          })
        ];

      name = "unlock-server-recipients";
      globalTimeout = 20 * 60;
      idr.test.storePaths = [top.self.packages.${system}.default];
      defaults.environment.variables.SOPS_EDITOR = toString editSecret;
      containers = lib.optionalAttrs isLinux {machine = {};};
      nodes = lib.optionalAttrs (!isLinux) {
        machine = {
          virtualisation = {
            memorySize = 8192;
            cores = 8;
          };
          networking.useDHCP = false;
        };
      };

      testScript = ''
        import json
        import shlex

        def operator(command):
            return machine.succeed(
                "su - operator -c " + shlex.quote("cd project && " + command),
                timeout=900,
            )

        start_all()
        machine.wait_for_unit("sshd.service")

        with subtest("update team membership and enter the shell to grant disk-key access"):
            operator("nix flake update team")
            operator("direnv allow")
            operator("direnv exec . idr-mk-role some-role </dev/null")
            operator(
                "sed -i '/networking.hostName =/a\\      "
                "idr.roles.''${top.self.idr.meta.roles.some-role.name}.enable = true;' "
                "nix/machine/test-machine/configuration.nix"
            )

        with subtest("the operator can decrypt all secrets while the unlock server can decrypt only the disk key"):
            operator("direnv exec . sops nix/role/some-role/secrets.enc.json")
            operator("git add nix/role/some-role/secrets.enc.json")
            operator("test ! -e .data/machine-host-key/test-machine")
            secrets = operator("printf '%s\\n' nix/machine/test-machine/*.enc.json nix/role/some-role/secrets.enc.json").splitlines()
            for path in secrets:
                operator("direnv exec . sops decrypt --output /dev/null " + shlex.quote(path))
                decrypt = (
                    "direnv exec . env -u SOPS_AGE_KEY_CMD "
                    "SOPS_AGE_KEY_FILE=\"$HOME\"/.config/idr/unlock-server.age "
                    "sops decrypt --output /dev/null " + shlex.quote(path)
                )
                if path.endswith("disk-key.enc.json"):
                    operator(decrypt)
                else:
                    failure = machine.fail("su - operator -c " + shlex.quote("cd project && " + decrypt + " 2>&1"), timeout=900)
                    assert "Failed to get the data key" in failure, failure

        with subtest("the unlock server's lab VM takes the place of the server for lab machines, with its lab keys"):
            for path in operator("printf '%s\\n' nix/machine/test-machine/*.lab.json").splitlines():
                for identity in ["lab-unlock-server", "unlock-server"]:
                    decrypt = (
                        "direnv exec . env -u SOPS_AGE_KEY_CMD "
                        "SOPS_AGE_KEY_FILE=\"$HOME\"/.config/idr/" + identity + ".age "
                        "sops decrypt --output /dev/null " + shlex.quote(path)
                    )
                    if identity == "lab-unlock-server" and path.endswith("disk-key.lab.json"):
                        operator(decrypt)
                    else:
                        failure = machine.fail("su - operator -c " + shlex.quote("cd project && " + decrypt + " 2>&1"), timeout=900)
                        assert "Failed to get the data key" in failure, failure
            authorized = "nixosConfigurations.test-machine.config.boot.initrd.network.ssh.authorizedKeys"
            keys = {
                flavour: json.loads(operator("direnv exec . nix eval --json .#" + flavour + authorized))
                for flavour in ["", "idr.lab."]
            }
            server = " ".join(operator("cat ~/.config/idr/unlock-server-ssh.pub").split()[:2])
            lab_server = " ".join(operator("cat ~/.config/idr/lab-unlock-server-ssh.pub").split()[:2])
            in_initrd = lambda key, flavour: any(key in line for line in keys[flavour])
            assert in_initrd(server, "") and not in_initrd(lab_server, ""), keys
            assert in_initrd(lab_server, "idr.lab.") and not in_initrd(server, "idr.lab."), keys
      '';
    });
  };
}
