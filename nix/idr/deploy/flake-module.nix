top: {
  lib,
  config,
  getSystem,
  ...
}: let
  inherit (top.idr-lib) lab;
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

  # A node default yields to the project's settings. Apply a machine's
  # minimum only to its system profile, after those settings have merged.
  minimums =
    lib.concatMapAttrs (name: machine: let
      minimum = machine.config.idr.deploy.minimumActivationTimeout or 0;
    in {
      ${name} = minimum;
      ${lab.vm name} = minimum;
    })
    config.flake.nixosConfigurations;
  withActivationTimeout = deploy: name: node: let
    # deploy-rs takes the first non-null value, or 240 seconds.
    timeouts = map (level: level.activationTimeout or null) [node.profiles.system node deploy];
    minimum = minimums.${name};
    timeout = lib.findFirst (value: value != null) (lib.max minimum 240) timeouts;
  in
    if minimums ? ${name} && node ? profiles.system
    then
      lib.recursiveUpdate node {
        profiles.system.activationTimeout = assert lib.assertMsg (timeout >= minimum)
        "The system profile of ${name} needs an activationTimeout of at least ${toString minimum} seconds, but the effective value is ${toString timeout}."; timeout;
      }
    else node;
  # deploy-rs reads no other nodes than the project's own, so a lab machine's
  # node is among them. Its name and host are known without the lab flavour,
  # which the shell's SSH configuration must not evaluate. The project's
  # settings of the node are in both flavours, so the lab flavour's profiles
  # have them.
  labNodes = deploy:
    lib.optionalAttrs (!lab.enable) (lib.concatMapAttrs (name: machine: let
      node = config.flake.idr.lab.deploy.nodes."lab-${name}";
    in
      lib.optionalAttrs (machine.config.system.build ? idrQemu) (
        assert lib.assertMsg (!(config.flake.nixosConfigurations ? "lab-${name}")) "The machine lab-${name} has the name of the lab VM of ${name}. Rename one of them.";
        assert lib.assertMsg ((deploy.nodes."lab-${name}".hostname or "lab-${name}") == "lab-${name}") "The deploy node lab-${name} has the name of the lab VM of ${name}, whose system it would get. Rename it."; {
          "lab-${name}" =
            {hostname = "lab-${name}";}
            // (deploy.nodes."lab-${name}" or {})
            // {inherit (node) profiles activationTimeout;};
        }
      ))
    config.flake.nixosConfigurations);
in {
  options.flake.deploy = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    apply = deploy: deploy // {nodes = lib.mapAttrs (withActivationTimeout deploy) deploy.nodes // labNodes deploy;};
    description = ''
      deploy-rs configuration. Each NixOS configuration has a system profile
      that deploys to its networking.hostName by default. Its
      activationTimeout must cover the machine's idr.deploy.minimumActivationTimeout.
    '';
  };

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
      defaultTimeout =
        if rolling == null
        then 600
        else 0;
      activationTimeout = lib.mkDefault (lib.defaultTo (lib.max minimums.${name} defaultTimeout) (config.flake.deploy.activationTimeout or null));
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
        ${lab.vm name} = {
          hostname = lib.mkDefault (lab.vm name);
          inherit activationTimeout;
          profiles = profiles (lab.vm name);
        };
      })
    config.flake.nixosConfigurations;
  };
}
