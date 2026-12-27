top: {
  lib,
  config,
  getSystem,
  ...
}: let
  sshConfigFor = system:
    import ./ssh-config.nix {
      inherit lib;
      deploy = config.flake.deploy;
      projectConfig = (getSystem system).devshells.default.idr.sshConfig;
    };
  deployRs = lib.mapAttrs (system: _:
    import ./deploy-rs.nix {
      inherit (top) inputs;
      inherit system;
    })
  top.inputs.deploy-rs.lib;
in {
  options.flake.deploy = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    description = ''
      deploy-rs configuration. Each NixOS configuration has a system profile
      that deploys to its networking.hostName by default.
    '';
  };

  config.flake.modules.devshell.idr = lib.modules.importApply ./devshell.nix top;

  config.flake.deploy = {
    sshUser = lib.mkDefault "root";
    fastConnection = lib.mkDefault true;
    nodes = lib.concatMapAttrs (name: machine: let
      inherit (machine) pkgs;
      inherit (pkgs.stdenv.hostPlatform) system;
      inherit (machine.config.system) build;
      sshConfig = sshConfigFor system;
      isMicroVM = machine.config.idr.microvmGuest.enable or false;
      guestAddress = machine.config.idr.microvmGuest.network.ipv4Address or null;
      rolling = machine.config.idr.mesh.rollingActivationSeconds or null;
      # Reserve two minutes for local activation in addition to the mesh waits.
      defaultTimeout =
        if rolling == null
        then 600
        else rolling + 120;
      activationTimeout = lib.mkDefault (config.flake.deploy.activationTimeout or defaultTimeout);
      baseActivation = deployRs.${system}.lib.activate.nixos machine;
      activation =
        if isMicroVM
        then machine.config.idr.microvmGuest.guardActivation {activation = baseActivation;}
        else baseActivation;
      profiles = qemuProcess: {
        system = {
          user = lib.mkDefault "root";
          path = lib.mkDefault (activation.overrideAttrs (old: {
            passthru =
              (old.passthru or {})
              // {
                idr =
                  build.idr
                  // {
                    inherit qemuProcess;
                    globalSshOpts = config.flake.deploy.sshOpts or [];
                  };
              };
          }));
        };
      };
    in
      {
        ${name} =
          {
            hostname = lib.mkDefault (
              if isMicroVM && guestAddress != null
              then guestAddress
              else machine.config.networking.hostName
            );
            sshOpts = lib.mkDefault (lib.optionals (!sshConfig.hasPackagePaths) ["-F" sshConfig.common]);
            profiles = profiles null;
          }
          // lib.optionalAttrs (rolling != null) {inherit activationTimeout;};
      }
      // lib.optionalAttrs (machine.config.system.build ? idrQemu) {
        "vm-${name}" = {
          hostname = lib.mkDefault "vm-${name}";
          inherit activationTimeout;
          profiles = profiles "vm-${name}";
        };
      })
    config.flake.nixosConfigurations;
  };
}
