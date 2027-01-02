{
  description = "Infrastructure done right";
  outputs = inputs @ {
    self,
    flake-parts,
    nixpkgs,
    ...
  }:
    flake-parts.lib.mkFlake {inputs = inputs // {idr = self;};} (top @ {
      config,
      withSystem,
      moduleWithSystem,
      ...
    }: let
      idr-lib = import ./nix/lib/lib.nix {
        inherit (nixpkgs) lib;
        inherit (inputs) team;
        lab = top.idr-lab or false;
      };
      flakeModules = idr-lib.importFlakeModules ./nix top;
    in {
      idr.projectName = "idr";
      flake.lib = idr-lib;
      flake.modules.flake = flakeModules;
      flake.modules.nixos = {
        disko = inputs.disko.nixosModules.disko;
        disko-zfs = inputs.disko-zfs.nixosModules.default;
        sops = inputs.sops-nix.nixosModules.sops;
        impermanence = inputs.impermanence.nixosModules.impermanence;
      };
      imports = (nixpkgs.lib.attrValues flakeModules) ++ [];
      systems = import inputs.systems;

      idr.reminders.mdbook-readme-redirects = {
        description = ''
          Check whether the mdBook package from nixpkgs includes the
          README link fix from https://github.com/rust-lang/mdBook/pull/3244.

          Build the book with nixpkgs' mdBook and verify that links to README
          chapters and their headings reach the rendered pages. Once verified,
          remove nix/idr/documentation/mdbook.nix, its idr.packages entry in flake.nix,
          the mdbook.package default in nix/idr/documentation/flake-module.nix,
          and this reminder.
        '';
        lastReviewedAt = 1796410760; # 2026-12-04 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      idr.reminders.git-hooks-runner = {
        description = ''
          Check whether prek, the default hook runner of git-hooks.nix, still
          fails a commit when no hook is enabled ("No hooks found after
          filtering with the given selectors"), while git-hooks.nix installs
          its commit hook then too.

          Remove the `pre-commit.settings.package` default in
          nix/idr/git-hooks/flake-module.nix and build the checks
          external-role-secrets, development-git-hooks-check and
          development-git-hooks-commit. With prek, the example in
          docs/development-services.md adds
          `config.pre-commit.settings.package` for manual runs, not
          `pkgs.pre-commit`. Once the checks pass, remove this reminder.
        '';
        lastReviewedAt = 1796599510; # 2026-12-06 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      idr.reminders.process-compose-log-tail = {
        description = ''
          Check whether process-compose still loses the newest lines of a
          process's log when a client asks for more than 256 of them: start
          a process that prints 1,000 lines and run
          `process-compose process logs --tail 300 <name>`. The output must
          end with the process's last line.

          Once it does, let the local-vm-serial check read 1,000 lines again
          in nix/idr/qemu/checks/local-vm-serial.nix, build it, and remove
          this reminder.
        '';
        lastReviewedAt = 1796632371; # 2026-12-07 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      idr.reminders.deploy-rs-canary = {
        description = ''
          Check whether the deploy-rs input contains commit 61b01e23 of
          https://github.com/serokell/deploy-rs/pull/415: then
          `activation_confirmation` in src/bin/activate.rs removes its
          canary file when the confirmation fails.

          `nix flake update deploy-rs` brings it. Then remove
          nix/idr/deploy/remove-canary.patch and its line in
          nix/idr/deploy/deploy-rs.nix, build the checks project-ssh-config,
          local-vm-rollback and microvm-management, and remove this reminder.
        '';
        lastReviewedAt = 1798329600; # 2026-12-27 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      idr.reminders.lego-existing-key = {
        description = ''
          Check whether Lego registers an account key that a failed first run
          left unregistered, and never deletes the key: `handleRegistration`
          in cmd/cmd_accounts_register.go. Lego 5.6.0 instead fails every
          later run with accountDoesNotExist, and deletes a key that the
          server refuses to register.

          When nixpkgs has 5.10.0 or newer, the patch must also remove the
          deletion after a failure to set up the client, which is new there.
          Once Lego does both itself, use pkgs.lego in
          nix/idr/certs/package.nix, remove
          nix/idr/certs/lego-register-existing-key.patch, build the check
          certificates-renew, and remove this reminder.
        '';
        lastReviewedAt = 1798329600; # 2026-12-27 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      perSystem = {
        pkgs,
        system,
        lib,
        ...
      }: {
        idr.documentation.assets = ["LICENSE" "nix/ipsec/checks/failover.nix" "nix/rabbitmq/checks/examples.nix"];
        # Projects build their documentation with this mdBook by default.
        idr.packages.mdbook = {
          package = pkgs.callPackage ./nix/idr/documentation/mdbook.nix {};
          update = pkgs.writers.writeNu "update-mdbook" ''
            exec ${lib.getExe pkgs.nix-update} --flake mdbook --version=branch
          '';
        };
        idr.documentation.nixdoc.libs = [
          {
            path = "${self}/nix/lib/lib.nix";
            prefix = "lib";
          }
        ];
      };
    });
  inputs = {
    team = {
      url = "file+file:///dev/null";
      flake = false;
    };

    nixpkgs.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-26.11";

    nixpkgs-unstable.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-unstable";

    determinate-nix = {
      url = "git+https://github.com/DeterminateSystems/nix-src?shallow=1";
      # Machines keep every input for offline rebuilds. Nix's own test and
      # development inputs would each add a copy of nixpkgs; reuse ours instead.
      # Following the root flake ("") would make project input graphs cyclic.
      inputs = {
        nixpkgs.follows = "nixpkgs";
        nixpkgs-regression.follows = "nixpkgs";
        nixpkgs-23-11.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        git-hooks-nix.follows = "git-hooks-nix";
      };
    };

    flake-parts.url = "git+https://github.com/hercules-ci/flake-parts?shallow=1";

    systems.url = "git+https://github.com/nix-systems/default?shallow=1";

    devshell = {
      url = "git+https://github.com/numtide/devshell?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    deploy-rs = {
      url = "git+https://github.com/serokell/deploy-rs?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    nixos-images = {
      url = "git+https://github.com/nix-community/nixos-images?shallow=1";
      inputs = {
        nixos-stable.follows = "nixpkgs";
        nixos-unstable.follows = "nixpkgs-unstable";
      };
    };

    disko = {
      url = "git+https://github.com/nix-community/disko?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    disko-zfs = {
      url = "git+https://github.com/numtide/disko-zfs?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        disko.follows = "disko";
      };
    };

    sops-nix = {
      url = "git+https://github.com/Mic92/sops-nix?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    impermanence = {
      url = "git+https://github.com/nix-community/impermanence?shallow=1";
      inputs = {
        home-manager.follows = "home-manager";
        nixpkgs.follows = "nixpkgs";
      };
    };

    microvm = {
      url = "git+https://github.com/microvm-nix/microvm.nix?shallow=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "git+https://github.com/nix-community/home-manager?shallow=1&ref=release-26.11";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    git-hooks-nix = {
      url = "git+https://github.com/cachix/git-hooks.nix?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    treefmt-nix = {
      url = "git+https://github.com/numtide/treefmt-nix?shallow=1";
      inputs = {
        nixpkgs.follows = "nixpkgs";
      };
    };

    # Sources only: idr builds the packages with its own nixpkgs, so the
    # flake's inputs stay out of the lock. See nix/nix-grpc-store.
    nix-grpc-store = {
      url = "git+https://github.com/Mic92/nix-grpc-store?shallow=1&ref=refs/tags/v1.0.0";
      flake = false;
    };

    process-compose-flake.url = "git+https://github.com/Platonic-Systems/process-compose-flake?shallow=1";

    services-flake.url = "git+https://github.com/juspay/services-flake?shallow=1";
  };
}
