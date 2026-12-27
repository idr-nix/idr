top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
    sshModule = pkgs.writeText "project-ssh-flake-module.nix" ''
      top: {
        perSystem = {
          devshells.default.idr.sshConfig = '''
            Host build-host
              HostName 127.0.0.1
              User deploy
              Port 2222
              ControlMaster auto
              ControlPath /home/operator/.ssh/idr-%C
          ''';
        };
        flake.deploy.nodes = let
          inherit (top.config.flake.nixosConfigurations.test-machine) pkgs;
          deployRs = import "''${top.inputs.idr}/nix/idr/deploy/deploy-rs.nix" {
            inherit (top.inputs.idr) inputs;
            inherit (pkgs.stdenv.hostPlatform) system;
          };
        in
          pkgs.lib.genAttrs ["app-1" "app-2"] (version: {
            hostname = "user-host";
            sshUser = "deploy";
            profiles.app = {
              user = "deploy";
              profilePath = "/home/deploy/app";
              # Longer than the deployer needs to log in and confirm.
              path = deployRs.lib.activate.custom (pkgs.writeTextDir "version" version) "sleep 5";
            };
          });
      }
    '';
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
    in {
      imports = with top.self.modules.nixosTest; [base operator];

      name = "project-ssh-config";
      globalTimeout = 20 * 60;

      idr.test.storePaths = [top.self.packages.${system}.default];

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
        systemd.services.idr-project-fixture = {
          description = "Restore the project archive with project SSH settings";
          wantedBy = ["multi-user.target"];
          after = ["systemd-tmpfiles-setup.service"];
          path = [pkgs.coreutils pkgs.gnutar pkgs.gitMinimal];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "operator";
            Group = "operator";
            WorkingDirectory = "/home/operator";
          };
          script = ''
            tar -xf ${project}/project.tar
            git -C project init -q
            git -C project add -A
            mkdir project/nix/project-ssh
            cp ${sshModule} project/nix/project-ssh/flake-module.nix
          '';
        };
      };

      # Explicit SSH includes must be owned inside the container's user namespace.
      containerDefaults = {
        environment.etc."ssh/ssh_config".mode = "0644";
        programs.ssh.systemd-ssh-proxy.enable = false;
      };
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

        def ssh_config(arguments):
            output = operator("direnv exec . ssh -G " + arguments)
            return dict(line.split(" ", 1) for line in output.splitlines())

        start_all()
        machine.wait_for_unit("sshd.service")
        machine.wait_for_unit("idr-project-fixture.service")

        with subtest("load the project settings and connect using the development shell's SSH command"):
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
            ssh_opts = json.loads(operator("nix --offline eval --json .#deploy.nodes.test-machine.sshOpts"))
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
      '';
    });
  };
}
