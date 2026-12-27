top: {
  lib,
  pkgs,
  config,
  inputs,
  ...
}: let
  inherit (pkgs.stdenv.hostPlatform) system;
  cfg = config.idr;

  scripts = ../scripts;
  hostDirectory = name: "$(${pkgs.nushell}/bin/nu -n --no-std-lib --no-history -c ${lib.escapeShellArg ''
    use ${scripts}/idr-common.nu [host-data-dir]
    let directory = host-data-dir | path join "${name}" | path expand
    mkdir $directory
    $directory
  ''})";

  # Upstream already tests this version; its debug test build needs much memory.
  cleanupNu =
    (pkgs.nushell.override {
      additionalFeatures = features: features ++ ["ctrlc/termination"];
    })
    .overrideAttrs {doCheck = false;};

  # Nushell would expand '~', '*' and '...' in its own arguments.
  sshLauncher = pkgs.writers.writeNu "idr-ssh" ''
    def main [] {
      let args = open --raw /dev/fd/3 | into binary | decode utf-8 | split row (char nul) | drop 1
      let options = if $env.IDR_SSH_CONFIG? != null {
        ["-F" $env.IDR_SSH_CONFIG]
      } else {
        let options = $env.SSH_OPTS? | default ""
        $"[($options)]" | from nuon
      }
      # Preserve explicit caller trust settings, including disk-unlock verification.
      let options = if ($args | any {|arg| $arg =~ '(?i)^(-o)?UserKnownHostsFile[=\s]' }) {
        $options | where {|arg| ($arg | describe) != 'string' or $arg !~ '(?i)^-oUserKnownHostsFile[=\s]' }
      } else {
        $options
      }
      exec ${pkgs.openssh}/bin/ssh ...$options ...$args
    }
  '';
  ssh = pkgs.writeShellScriptBin "ssh" ''
    exec ${sshLauncher} 3< <(for argument; do printf '%s\0' "$argument"; done)
  '';

  idr-mk-project = pkgs.writeShellApplication {
    name = "idr-mk-project";

    runtimeInputs = with pkgs; [
      copier
      shellcheck-minimal
    ];

    text = ''
      if [[ "''${1:-}" == "-h" || "''${1:-}" == "--help" ]]; then
        echo "Usage: idr-mk-project DESTINATION [COPIER_OPTIONS...]"
        exit 0
      fi

      dest="$1"
      shift
      mkdir -p "$dest"
      cd "$dest"
      if ! [[ -f flake.lock ]]; then
        cp ${top.self}/flake.lock flake.lock
      fi
      # The calling shell's project may have set it to its own directory.
      unset PRJ_DATA_DIR
      export IDR_GIT_URL="https://github.com/idr-nix/idr?shallow=1"
      export IDR_GIT_REF="refs/heads/main"
      export IDR_GIT_REV="${top.self.rev or ""}"
      export IDR_GIT_DIRTY_REV="${top.self.dirtyRev or ""}"
      export IDR_GIT_DIRTY_SHORT_REV="${top.self.dirtyShortRev or ""}"
      export IDR_GIT_LAST_MODIFIED="${toString (top.self.lastModified or 0)}"
      export IDR_GIT_NAR_HASH="${top.self.narHash}"
      export IDR_PATH="${top.self}"
      export IDR_SETUP_PROJECT=${lib.getExe idr-setup-project}
      copier copy --trust ${top.self}/templates/project . "$@" -d idr_path=${top.self}
    '';
  };

  idr-setup-project = pkgs.writeShellApplication {
    name = "idr-setup-project";
    runtimeInputs = with pkgs; [nushell];
    text = ''
      exec nu -n --no-std-lib --no-history ${scripts}/idr-setup-project.nu "$@"
    '';
  };
  idr-mk-machine = pkgs.writeShellApplication {
    name = "idr-mk-machine";
    runtimeInputs = with pkgs; [nushell copier];
    text = ''
      export IDR_PATH="${top.self}"
      export TEMPLATES_DIR=${lib.escapeShellArg cfg.templatesDir}
      export IDR_NIXOS_RELEASE=${lib.escapeShellArg cfg.nixosRelease}
      exec nu -n --no-std-lib --no-history ${scripts}/idr-mk-machine.nu "$@"
    '';
  };
  idr-with-project-lock = pkgs.writeShellApplication {
    name = "idr-with-project-lock";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      exec ${lib.getExe cleanupNu} -n --no-std-lib --no-history ${scripts}/idr-with-project-lock.nu "$@"
    '';
  };
in {
  # Evaluate package paths alongside environment
  # values, before constructing the shell.
  options.devshell.shell = lib.mkOption {
    internal = true;
    apply = shell:
      (builtins.parallel or (_: result: result)) [
        config.devshell.startup_env
        (lib.concatMapStrings toString config.devshell.packages)
      ]
      shell;
  };

  options.idr = {
    projectName = lib.mkOption {
      description = ''
        Project name
      '';
      type = lib.types.str;
    };
    sshConfig = lib.mkOption {
      description = ''
        SSH configuration added before the user's and system's configuration.
      '';
      type = lib.types.lines;
      default = "";
    };
    nixosRelease = lib.mkOption {
      description = ''
        NixOS release used as the initial stateVersion for generated machines.
      '';
      type = lib.types.str;
      internal = true;
      default = pkgs.lib.trivial.release;
    };
    flakeSource = lib.mkOption {
      description = ''
        Source of the flake that provides the development shell, used to recognize its checkout.
      '';
      type = lib.types.nullOr lib.types.path;
      internal = true;
      default = null;
    };
    templatesDir = lib.mkOption {
      description = ''
        Path to the templates directory used for generating project, machine, role, and module configurations.
      '';
      type = lib.types.path;
      internal = true;
      defaultText = "<idr-repo/templates>";
      default = "${top.self}/templates";
    };
    additionalPaths = lib.mkOption {
      description = ''
        Additional store paths to include in the devshell closure, ensuring offline availability.
      '';
      type = lib.types.listOf lib.types.path;
      default = [];
    };
  };

  imports = [
    {
      env = lib.mkBefore [
        {
          name = "IDR_DEFAULT_DATA_DIR";
          eval = "$([ -w \"$PRJ_ROOT\" ] && echo \"$PRJ_ROOT/.data\" || echo \"$PWD/.data\")";
        }
        {
          name = "PRJ_DATA_DIR";
          eval = "\${PRJ_DATA_DIR:-$IDR_DEFAULT_DATA_DIR}";
        }
        {
          name = "IDR_GCROOT";
          eval = hostDirectory "gcroot";
        }
        {
          name = "IDR_TMPDIR";
          eval = hostDirectory "tmp";
        }
        {
          name = "TMPDIR";
          eval = "$IDR_TMPDIR";
        }
        {
          name = "TMP";
          eval = "$TMPDIR";
        }
        {
          name = "TEMP";
          eval = "$TMPDIR";
        }
        {
          name = "PATH";
          prefix = "${pkgs.bashInteractive}/bin";
        }
      ];
    }
  ];

  config = {
    _module.args = {
      idrSsh = ssh;
      idrNu = cleanupNu;
    };
    commands = [
      {
        name = "idr-mk-project";
        package = idr-mk-project;
        help = "Initialize a project";
      }
      {
        name = "idr-mk-machine";
        package = idr-mk-machine;
        help = "Create a machine configuration";
      }
      {
        name = "ssh";
        package = lib.hiPrio ssh;
        help = "Connect over SSH using project configuration";
      }
    ];

    packages =
      [
        (pkgs.linkFarm "additional-paths" {
          ".additional-paths" = pkgs.writeClosure cfg.additionalPaths;
        })
      ]
      ++ (with pkgs; [
        alejandra
        nushell
        idr-setup-project
        idr-with-project-lock
        fd
        flock
      ]);

    devshell.startup_env = lib.mkForce ''
      ${lib.optionalString (cfg.flakeSource != null) ''
        # Find the enclosing flake without leaving the Git repository. Project
        # reminders use the match even when nix run falls back to a store path.
        __idr_checkout_root=$PWD
        until [[ -e "$__idr_checkout_root/flake.nix" || -e "$__idr_checkout_root/.git" || -z "$__idr_checkout_root" ]]; do
          __idr_checkout_root=''${__idr_checkout_root%/*}
        done
        if ${pkgs.diffutils}/bin/cmp -s "$__idr_checkout_root/flake.nix" ${lib.escapeShellArg "${cfg.flakeSource}/flake.nix"}; then
          __idr_checkout_root=''${__idr_checkout_root:-/}
          if [[ -n ''${IN_NIX_SHELL:-} || ''${DIRENV_IN_ENVRC:-} = 1 ]]; then
            PRJ_ROOT=$__idr_checkout_root
            # Another project's shell may have exported its own default.
            if [[ ''${PRJ_DATA_DIR:-} == "''${IDR_DEFAULT_DATA_DIR:-}" ]]; then
              unset PRJ_DATA_DIR
            fi
          fi
        else
          unset __idr_checkout_root
          # A nested nix run inherits IN_NIX_SHELL and PRJ_DATA_DIR from another
          # project's shell, which has its SSH configuration and builds there.
          if [[ -n ''${IN_NIX_SHELL:-} && ''${DIRENV_IN_ENVRC:-} != 1 ]]; then
            PRJ_ROOT=${lib.escapeShellArg "${cfg.flakeSource}"}
            PRJ_DATA_DIR=''${PRJ_DATA_DIR:+$PRJ_DATA_DIR/nested}
            # No later shell entry would replace or release the results.
            IDR_NO_BACKGROUND_BUILDS=1
          fi
        fi
      ''}
      if [[ -f "$PRJ_ROOT/.env" ]]; then
        set -a
        source "$PRJ_ROOT/.env"
        set +a
      fi
      export IDR_PROJECT_NAME=${lib.escapeShellArg config.idr.projectName}
      ${lib.concatStringsSep "\n" config.env}
    '';

    # Keep shell build tools available for offline rebuilds.
    idr.additionalPaths =
      [
        top.inputs.devshell.packages.${system}.default.stdenv.stdenv # support offline rebuild for devshell
      ]
      ++ (with pkgs; [
        stdenv # support offline rebuild for devshell
        jq.dev # support offline rebuild for pkgs.writeClosure
        nixos-render-docs # support offline documentation for newly added modules
        (nixosOptionsDoc {options = {};}).optionsJSON.inputDerivation # support offline option documentation rebuilds
      ]);
  };
}
