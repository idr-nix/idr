top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    userConfig = pkgs.writeText "operator-ssh-config" ''
      Host build-host
        HostName 192.0.2.40
        User user-setting
        Port 2201
      Host user-host
        HostName 127.0.0.1
        User deploy
        Port 2222
      Host test-machine
        ControlPersist 10m
      Host *
        ControlMaster auto
        ControlPath /tmp/user-ssh-%r@%h:%p
    '';
  in {
    checks.project-ssh-config = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (pkgs.stdenv.hostPlatform) isLinux;
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
      devshell = top.self.packages.${system}.default;
      sshModule = pkgs.writeText "project-ssh-flake-module.nix" ''
        (${builtins.readFile ./fixtures/ssh-project.nix}) "${system}"
      '';
      deployRs = import ../deploy-rs.nix {
        inherit (top) inputs;
        inherit system;
      };
      previous = deployRs.lib.activate.custom top.inputs.nixpkgs.legacyPackages.${system}.emptyDirectory "/etc/activate-fixture previous";
      fixture = import ./fixtures/ssh-project.nix system top {inherit lib;};
      inherit (fixture.flake.deploy) nodes;
      candidate = nodes.first.profiles.system.path;
      versions = [nodes.app-1.profiles.app.path nodes.app-2.profiles.app.path];
    in {
      imports = with top.self.modules.nixosTest; [base operator];

      name = "project-ssh-config";
      globalTimeout = 20 * 60;

      # The containers share the store but keep separate Nix databases.
      idr.test.storePaths = [devshell previous candidate] ++ versions;

      defaults = {pkgs, ...}: {
        services.openssh = {
          enable = true;
          startWhenNeeded = false;
          ports = [2222];
          authorizedKeysFiles = ["/var/lib/ssh-fixture/authorized_keys"];
          authorizedKeysInHomedir = false;
          settings = {
            AllowUsers = ["deploy" "operator"];
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
          };
        };
        users.users.deploy = {
          isNormalUser = true;
          hashedPassword = "*";
        };
        users.users.operator.hashedPassword = "*";
        programs.ssh.extraConfig = ''
          Host build-host
            HostName 192.0.2.30
            User system-setting
            Port 2200
          Host system-host
            HostName 127.0.0.1
            User deploy
            Port 2222
          Host *
            IdentityFile /home/operator/.ssh/id_ed25519
            IdentitiesOnly yes
            StrictHostKeyChecking accept-new
            BatchMode yes
            ConnectTimeout 10
        '';
        systemd.tmpfiles.rules = [
          "d /home/operator/.ssh 0700 operator operator -"
          "C /home/operator/.ssh/config 0600 operator operator - ${userConfig}"
          "d /var/lib/ssh-fixture 0755 root root -"
        ];
        systemd.services.ssh-fixture = {
          description = "Authorize the operator's test key for local SSH connections";
          requiredBy = ["sshd.service"];
          before = ["sshd.service"];
          after = ["systemd-tmpfiles-setup.service"];
          path = [pkgs.coreutils pkgs.openssh];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            ssh-keygen -q -t ed25519 -N "" -f /home/operator/.ssh/id_ed25519
            chown operator:operator /home/operator/.ssh/id_ed25519*
            install -m 0644 /home/operator/.ssh/id_ed25519.pub /var/lib/ssh-fixture/authorized_keys
          '';
        };
        environment.etc."activate-fixture".source = pkgs.writers.writeNu "activate-fixture" ''
          def main [generation: string] {
            $"($generation)\n" | save --append /home/deploy/activations
            if $generation == "candidate" {
              if ("/run/refuse" | path exists) { error make {msg: "Refusing the candidate"} }
              sleep 2sec
            }
          }
        '';
      };

      # Explicit SSH includes must be owned inside the container's user namespace.
      containerDefaults = {
        environment.etc."ssh/ssh_config".mode = "0644";
        programs.ssh.systemd-ssh-proxy.enable = false;
      };
      containers = lib.optionalAttrs isLinux {
        machine = {};
        peer = {};
      };

      nodes = lib.optionalAttrs (!isLinux) {
        peer.networking.useDHCP = false;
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

        def operator(command, *, fails=False):
            run = machine.fail if fails else machine.succeed
            return run(
                "su - operator -c " + shlex.quote("cd project && " + command),
                timeout=900,
            )

        def ssh_config(arguments):
            output = operator("direnv exec . ssh -G " + arguments)
            return dict(line.split(" ", 1) for line in output.splitlines())

        start_all()
        machine.wait_for_unit("sshd.service")

        with subtest("load the project settings and connect using the development shell's SSH command"):
            machine.succeed("su - operator -c '${devshell}/bin/idr-mk-project project'")
            operator("mkdir nix/project-ssh && cp ${sshModule} nix/project-ssh/flake-module.nix")
            operator("git add nix/project-ssh/flake-module.nix")
            operator("direnv allow")
            assert operator("direnv exec . ssh build-host whoami").strip() == "deploy"
            assert operator("direnv exec . ssh -l operator build-host whoami").strip() == "operator"
            assert operator("direnv exec . ssh user-host whoami").strip() == "deploy"
            assert operator("direnv exec . ssh system-host whoami").strip() == "deploy"

        with subtest("project SSH settings take precedence over user and system configuration"):
            settings = ssh_config("build-host")
            assert settings["hostname"] == "127.0.0.1", settings
            assert settings["user"] == "deploy", settings
            assert settings["port"] == "2222", settings
            assert settings["controlmaster"] == "auto", settings
            assert settings["controlpath"].startswith("/home/operator/.ssh/idr-"), settings

        with subtest("multiplexing stays off for other hosts despite the user's settings"):
            settings = ssh_config("user-host")
            assert settings["controlmaster"] == "false", settings
            # OpenSSH omits ControlPath from -G output when it is set to none.
            assert "controlpath" not in settings, settings

        with subtest("command-line options take precedence over the project's SSH configuration"):
            settings = ssh_config("-o HostName=192.0.2.50 -l operator -p 2223 build-host")
            assert settings["hostname"] == "192.0.2.50", settings
            assert settings["user"] == "operator", settings
            assert settings["port"] == "2223", settings
            assert ssh_config("build-host printf 123 true")["hostname"] == "127.0.0.1"
            assert ssh_config("-p 2222 -o UserKnownHostsFile=/dev/null build-host")["userknownhostsfile"] == "/dev/null"

        with subtest("deployment SSH options disable the user's persistent connection sharing"):
            ssh_opts = json.loads(operator("nix --offline eval --json .#deploy.nodes.first.sshOpts"))
            assert "-F" in ssh_opts, ssh_opts
            settings = ssh_config("test-machine " + shlex.join(ssh_opts))
            assert settings["controlpersist"] == "600", settings
            assert settings["controlmaster"] == "false", settings
            assert "controlpath" not in settings, settings

        with subtest("a version that was rolled back without a confirmation stays when it is deployed again"):
            deploy = "direnv exec . deploy -s .#{} -- --offline"
            deployed = "direnv exec . ssh user-host cat /home/deploy/app/version"
            operator(deploy.format("app-1"))
            path = operator("nix --offline build --no-link --print-out-paths .#deploy.nodes.app-2.profiles.app.path").strip()
            # As when the deployer is cut off before it confirms.
            unconfirmed = (
                f"direnv exec . ssh user-host {path}/activate-rs activate {path} --profile-path /home/deploy/app"
                " --temp-path /tmp --confirm-timeout 1 --auto-rollback --magic-rollback 2>&1"
            )
            output = machine.fail("su - operator -c " + shlex.quote("cd project && " + unconfirmed))
            assert "Timeout elapsed for confirmation" in output, output
            assert operator(deployed) == "app-1"
            operator(deploy.format("app-2"))
            assert operator(deployed) == "app-2"

        with subtest("failure of the second activation rolls back both profiles, each with its own timeout"):
            peer.wait_for_unit("sshd.service")
            public_key = machine.succeed("cat /home/operator/.ssh/id_ed25519.pub")
            peer.succeed("printf %s " + shlex.quote(public_key) + " > /var/lib/ssh-fixture/authorized_keys", "touch /run/refuse")
            profile = "/home/deploy/profile"
            for target in (machine, peer):
                target.succeed(f"su - deploy -c 'nix-env -p {profile} --set ${previous}'")

            operator("mkdir nix/short && echo 'top: {...}: {flake.deploy.activationTimeout = 1;}' > nix/short/flake-module.nix")
            operator("git add nix/short/flake-module.nix")
            output = operator("nix --offline eval .#deploy.nodes.first.profiles.system.activationTimeout 2>&1", fails=True)
            assert "at least 2460 seconds" in output, output
            operator("git rm -f nix/short/flake-module.nix")
            output = operator("direnv exec . deploy -s --debug-logs --targets .#first .#second 2>&1", fails=True)
            assert "--activation-timeout 2460" in output and "--activation-timeout 900" in output, output
            # deploy-rs can report failure while the remote rollback is still running.
            for target in (machine, peer):
                target.wait_until_succeeds("grep -qx previous /home/deploy/activations", timeout=30)
                assert target.succeed("cat /home/deploy/activations").splitlines() == ["candidate", "previous"]
                assert target.succeed(f"readlink -f {profile}").strip() == "${previous}"
      '';
    });
  };
}
