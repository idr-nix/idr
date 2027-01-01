top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
  in {
    checks.mk-role = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (pkgs.stdenv.hostPlatform) isLinux;
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
    in {
      imports = with top.self.modules.nixosTest; [base operator];

      name = "mk-role";
      globalTimeout = 15 * 60;

      idr.test.storePaths = [top.self.packages.${system}.default];

      defaults = {pkgs, ...}: {
        systemd.services.idr-project-fixture = {
          description = "Restore the mk-project archive";
          wantedBy = ["multi-user.target"];
          after = ["systemd-tmpfiles-setup.service"];
          path = [pkgs.gnutar pkgs.gitMinimal];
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
          '';
        };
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
        import re
        import shlex

        def operator(command):
            return machine.succeed(
                "su - operator -c " + shlex.quote("cd project && " + command),
                timeout=600,
            )

        start_all()
        machine.wait_for_unit("idr-project-fixture.service")
        operator("direnv allow")

        def role_name(name):
            full = operator("nix eval --raw " + shlex.quote('.#idr.meta.roles."' + name + '".name'))
            assert re.fullmatch(re.escape(name) + "-[0-9a-f]{12}", full), full
            return full

        with subtest("create the documented role and track its generated files"):
            operator("direnv exec . idr-mk-role some-role </dev/null")
            operator(
                "git ls-files --error-unmatch nix/role/flake-module.nix "
                "nix/role/some-role/flake-module.nix nix/role/some-role/nixos-module.nix"
            )
            operator("test ! -e nix/role/some-role/meta.json")
            some_role = role_name("some-role")

        with subtest("accept role names beginning with a digit"):
            operator("direnv exec . idr-mk-role 123-role </dev/null")
            operator(
                "git ls-files --error-unmatch "
                "nix/role/123-role/flake-module.nix nix/role/123-role/nixos-module.nix"
            )
            numeric_role = role_name("123-role")

        with subtest("settings in the generated conditional block stay disabled by default"):
            # One role reads what the other declares about itself.
            operator(
                "sed -i " + shlex.quote(
                    r'/idr.meta.roles.some-role.id =/a\  idr.meta.roles.some-role.webId = "aaaaaaaaaaaa";'
                ) + " nix/role/some-role/flake-module.nix"
            )
            messages = {
                "some-role": '"some-role enabled"',
                "123-role": '"123-role enabled beside ''${top.self.idr.meta.roles.some-role.webId}"',
            }
            for name, message in messages.items():
                role_config = (
                    r'/config = lib.mkIf cfg.enable {/a\    '
                    'environment.etc."role-message-' + name + '".text = ' + message + ';'
                )
                operator(
                    "sed -i " + shlex.quote(role_config) + " nix/role/" + name + "/nixos-module.nix"
                )
            expression = (
                'host: with host.pkgs.lib; { enabled = { '
                'some-role = host.config.idr.roles."' + some_role + '".enable; '
                '"123-role" = host.config.idr.roles."' + numeric_role + '".enable; }; '
                'messages = mapAttrs (_: file: file.text) '
                '(filterAttrs (name: _: hasPrefix "role-message-" name) host.config.environment.etc); }'
            )
            evaluate = (
                "direnv exec . nix eval --json .#nixosConfigurations.test-machine --apply "
                + shlex.quote(expression)
            )
            state = json.loads(operator(evaluate))
            assert state == {"enabled": {"some-role": False, "123-role": False}, "messages": {}}, state

        with subtest("enable the roles by the names in their metadata"):
            role_enables = (
                r'/networking.hostName =/a\      '
                'idr.roles.''${top.self.idr.meta.roles.some-role.name}.enable = true; '
                'idr.roles.''${top.self.idr.meta.roles."123-role".name}.enable = true;'
            )
            operator(
                "sed -i " + shlex.quote(role_enables) + " nix/machine/test-machine/configuration.nix"
            )
            state = json.loads(operator(evaluate))
            assert state == {
                "enabled": {"some-role": True, "123-role": True},
                "messages": {
                    "role-message-some-role": "some-role enabled",
                    "role-message-123-role": "123-role enabled beside aaaaaaaaaaaa",
                },
            }, state
      '';
    });
  };
}
