top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mk-project-git = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (pkgs.stdenv.hostPlatform) isLinux;
      devshell = top.self.packages.${config.node.pkgs.stdenv.hostPlatform.system}.default;
    in {
      imports = with top.self.modules.nixosTest; [base operator ssh-git];

      name = "mk-project-git";
      globalTimeout = 15 * 60;

      idr.test.storePaths = [devshell];
      idr.test.sshGit.repositories = [
        {
          source = top.self;
          url = "git+https://github.com/idr-nix/idr";
        }
      ];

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
        import shlex

        start_all()
        machine.wait_for_unit("sshd.service")

        with subtest("bootstrap the public IDR URL without SSH credentials"):
            machine.succeed("test ! -e /home/operator/.ssh/id_ed25519")
            output = machine.succeed(
                "su - operator -c 'GIT_SSH_COMMAND=false GIT_TERMINAL_PROMPT=0 nix run \"git+https://github.com/idr-nix/idr\" -- idr-mk-project path/to/project 2>&1'",
                timeout=600,
            )
            assert "IDR reminders need review" not in output, output
            machine.succeed(
                "su - operator -c 'cd path/to/project && test -f .env && "
                "git ls-files --error-unmatch flake.nix flake.lock .envrc .gitignore'"
            )

        with subtest("create a second project from the first project's shell without changing the first"):
            create = (
                'state() { git status --porcelain; cat .data/*/ssh/*.conf .data/*/builds/*/request; }; '
                'before=$(state); '
                'nix run "git+https://github.com/idr-nix/idr" -- idr-mk-project ../second; '
                'test "$(state)" = "$before"; '
                "grep -q 'projectName = \"second\";' ../second/flake.nix; "
                "test -e ../second/.data/last-changed-files.json"
            )
            machine.succeed(
                "su - operator -c " + shlex.quote("cd path/to/project && nix develop -c bash -euc " + shlex.quote(create)),
                timeout=600,
            )

        with subtest("a shell entered from the first project's shell has its own data and leaves the first's VM disks alone"):
            second = (
                'test "$PRJ_DATA_DIR" = "$PWD/.data"; '
                'if PRJ_DATA_DIR=$first idr-mk-machine --recreate web; then exit 1; fi'
            )
            first = (
                'disk=$(dirname "$IDR_GCROOT")/web/qemu/disk.qcow2; mkdir -p "$(dirname "$disk")"; touch "$disk"; '
                'export first=$PRJ_DATA_DIR; cd ../second; '
                "nix develop -c bash -euc " + shlex.quote(second) + '; test -e "$disk"'
            )
            machine.succeed(
                "su - operator -c " + shlex.quote("cd path/to/project && nix develop -c bash -euc " + shlex.quote(first)),
                timeout=600,
            )
      '';
    });
  };
}
