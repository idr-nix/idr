{
  description = "Infrastructure done right";
  outputs = inputs @ {
    self,
    flake-parts,
    nixpkgs,
    ...
  }: let
    idr-lib = import ./nix/lib/lib.nix {
      inherit (nixpkgs) lib;
      inherit (inputs) team;
    };
  in
    flake-parts.lib.mkFlake {inputs = inputs // {idr = self;};} (top @ {
      config,
      withSystem,
      moduleWithSystem,
      ...
    }: let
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
          remove the mdBook source override in flake.nix and this reminder.
        '';
        lastReviewedAt = 1796410760; # 2026-12-04 UTC
        reviewIntervalSec = 90 * 24 * 60 * 60;
      };

      perSystem = {
        pkgs,
        system,
        lib,
        ...
      }: {
        idr.documentation.assets = ["LICENSE" "nix/ipsec/checks/failover.nix"];
        idr.documentation.mdbook.package = pkgs.mdbook.overrideAttrs {
          # Includes the fix for links to README chapters (mdBook #3244).
          src = pkgs.fetchFromGitHub {
            owner = "rust-lang";
            repo = "mdBook";
            rev = "b60b3ee736a327305ecdefd5768b42d95eb05b56";
            hash = "sha256-1kocaY+cdWRaaj3sfpjwjEM7LZpRPtpBFvT/UrLj4r4=";
          };
          cargoHash = "sha256-TQuLHe3q1iUy1calH8FoFzk/4VnR9vVVs/Xf5iQ92vI=";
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

    process-compose-flake.url = "git+https://github.com/Platonic-Systems/process-compose-flake?shallow=1";

    services-flake.url = "git+https://github.com/juspay/services-flake?shallow=1";
  };
}
