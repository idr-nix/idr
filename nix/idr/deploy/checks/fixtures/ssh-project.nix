system: top: {lib, ...}: let
  inherit (top.inputs) idr nixpkgs;
  pkgs = nixpkgs.legacyPackages.${system};
  deployRs = import "${idr}/nix/idr/deploy/deploy-rs.nix" {
    inherit (idr) inputs;
    inherit system;
  };
  targets = {
    first = "build-host";
    second = "peer";
  };
in {
  perSystem.devshells.default.idr.sshConfig = ''
    Host build-host
      HostName 127.0.0.1
      User deploy
      Port 2222
      ControlMaster auto
      ControlPath /home/operator/.ssh/idr-%C
    Host peer
      Port 2222
  '';

  flake.nixosConfigurations = lib.mapAttrs (name: hostName:
    nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        idr.modules.nixos.deploy
        {
          networking = {inherit hostName;};
          idr.deploy.minimumActivationTimeout = 460;
        }
        {
          idr.deploy.minimumActivationTimeout =
            if name == "first"
            then 2460
            else 820;
        }
      ];
    })
  targets;

  flake.deploy = {
    sshUser = "deploy";
    nodes =
      lib.mapAttrs (name: _: {
        profiles.system = {
          user = "deploy";
          profilePath = "/home/deploy/profile";
          # Keep the test's SSH server running throughout both activations.
          path = deployRs.lib.activate.custom pkgs.emptyDirectory "/etc/activate-fixture candidate";
          activationTimeout = lib.mkIf (name == "second") 900;
        };
      })
      targets
      // lib.genAttrs ["app-1" "app-2"] (version: {
        hostname = "user-host";
        profiles.app = {
          user = "deploy";
          profilePath = "/home/deploy/app";
          # Longer than the deployer needs to log in and confirm.
          path = deployRs.lib.activate.custom (pkgs.writeTextDir "version" version) "sleep 5";
          activationTimeout = 60;
        };
      });
  };
}
