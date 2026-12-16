top: args @ {
  lib,
  config,
  flake-parts-lib,
  self,
  inputs,
  ...
}: {
  config.flake.modules.devshell.idr = lib.modules.importApply ./base.nix top;

  imports = [top.inputs.devshell.flakeModule];

  # process-compose-flake's option without its flake module, which would also
  # export each configuration as a package and a check. The idr command runs it.
  options.perSystem = flake-parts-lib.mkPerSystemOption ({pkgs, ...}: {
    options.process-compose = lib.mkOption {
      description = "Process Compose configurations, as in process-compose-flake.";
      type = lib.types.attrsOf (lib.types.submoduleWith {
        specialArgs = {inherit pkgs;};
        modules = ["${top.inputs.process-compose-flake}/nix/process-compose"];
      });
    };
    options.idr.devshell.passthru = lib.mkOption {
      type = lib.types.lazyAttrsOf (lib.types.lazyAttrsOf lib.types.raw);
      default = {};
      internal = true;
      description = "Derivations that background jobs and launchers build from the devshell package's passthru.";
    };
  });

  config.perSystem = {
    config,
    system,
    pkgs,
    self',
    ...
  }: let
    scripts = ../../scripts;
    sshConfigTemplate = import ../deploy/ssh-config.nix {
      inherit lib;
      deploy = args.config.flake.deploy;
      projectConfig = config.devshells.default.idr.sshConfig;
      extraConfig = self'.legacyPackages.idrQemuSshConfig;
    };
    sshTemplatePath = ".data/ssh/${system}.template";
    sshTemplate = pkgs.writeText "idr-ssh-config.template" (
      ''
        Host *
          ControlMaster no
          ControlPath none
          UserKnownHostsFile "''${PRJ_DATA_DIR}/@AGENT_PREFIX@.known_hosts" ~/.ssh/known_hosts ~/.ssh/known_hosts2

      ''
      + sshConfigTemplate.text
    );
    sshConfig =
      pkgs.writers.writeNuBin "idr-ssh-config" {
        makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.gitMinimal])];
      } ''
        source ${scripts}/idr-ssh-config.nu
      '';
  in {
    idr.files.${sshTemplatePath} = {
      content = sshTemplate;
      postWrite = ''
        ${lib.getExe sshConfig} "$PRJ_ROOT/${sshTemplatePath}" > /dev/null
      '';
    };

    devshells.default = {
      imports = [
        top.self.modules.devshell.idr
        (lib.modules.importApply ./background.nix {
          idr = top.self;
          project = self;
          inherit system;
          documentation = config.idr.documentation.enable;
          searchCatalogs = config.idr.search.enable;
        })
      ];
      devshell.prj_root_fallback.value = toString self;
      env = [
        {
          name = "SSH_OPTS";
          eval = ''"$(${lib.getExe sshConfig} --ssh-opts ${sshTemplate})"'';
        }
        {
          name = "PC_SOCKET_PATH";
          eval = "$(${pkgs.nushell}/bin/nu -n --no-std-lib --no-history -c ${lib.escapeShellArg ''
            use ${scripts}/idr-common.nu [host-socket-prefix]
            mkdir $env.PRJ_DATA_DIR
            $env.PRJ_DATA_DIR | path join $"(host-socket-prefix 'pc').sock"
          ''})";
        }
      ];
      commands = [
        {
          name = "idr";
          package = config.process-compose.idr.outputs.package;
          help = "Manage services. (process-compose wrapper)";
        }
      ];
      packages = top.self.lib.inputsFrom [
        config.process-compose.idr.services.outputs.devShell
      ];
      idr = {
        inherit (args.config.idr) projectName;
        flakeSource = toString self;
        nixosRelease = inputs.nixpkgs.lib.trivial.release;
        additionalPaths = [self] ++ (top.self.lib.collectFlakeInputs inputs);
      };
    };

    process-compose.idr = {
      cli.preHook = ''
        # Let Process Compose resolve the command and its options before adding a startup-only flag.
        completion_args=()
        for arg; do
          [[ "$arg" == -- ]] && break
          completion_args+=("$arg")
        done
        case "$(process-compose __completeNoDesc "''${completion_args[@]}" --keep-proj 2>/dev/null)" in
          --keep-project*)
            set -- --keep-project "$@"
            ;;
        esac
      '';
      cli.options = {
        use-uds = lib.mkDefault true;
        no-server = false;
      };
      imports = [
        top.inputs.services-flake.processComposeModules.default
      ];
    };

    packages.default =
      self'.devShells.default
      // {
        passthru =
          (self'.devShells.default.passthru or {})
          // config.idr.devshell.passthru
          // {
            deps =
              top.self.legacyPackages.${system}.idrOfflineDependencies
              // {
                # Built from the project's source, unlike IDR's own bundles.
                documentation-tools = pkgs.linkFarm "idr-offline-documentation-tools" {
                  dependencies = pkgs.writeClosure (builtins.attrValues (self'.packages.default.passthru.tools or {}));
                };
              };
          };
      };
  };
}
