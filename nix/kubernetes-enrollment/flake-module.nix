top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.kubernetes-enrollment = {
    config,
    pkgs,
    ...
  }: let
    files = lib.listToAttrs (top.idr-lib.concatMapServices (name: service: let
      en = service.idr.kubernetes-enrollment;
    in
      lib.optionals (service.idr ? kubernetes-enrollment) (
        lib.mapAttrsToList (kind: file: lib.nameValuePair "idr-enrollment-${name}-${kind}" file) ({
            bootstrap = en.bootstrapToken;
            serving = en.serving.cert;
          }
          // lib.optionalAttrs en.agent {agent = en.agentToken;})
      ))
    config.system.services);
  in {
    systemd.paths =
      lib.mapAttrs (_: file: {
        wantedBy = ["multi-user.target"];
        pathConfig.PathChanged = file.path;
      })
      files;
    systemd.services =
      lib.mapAttrs (name: file: {
        path = [config.systemd.package];
        unitConfig = {
          ConditionPathExists = file.path;
          StartLimitIntervalSec = 0;
        };
        serviceConfig = top.idr-lib.hardening.service {
          Type = "oneshot";
          DynamicUser = false;
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          ExecStart = top.idr-lib.tellSecretFollowers pkgs {
            inherit name;
            secrets = [file];
            restarted = config.idr.secrets-restarted;
          };
        };
      })
      files;
  };
  flake.modules.service = {
    kubernetes-enrollment = lib.modules.importApply ./worker.nix top;
    kubernetes-registrar = lib.modules.importApply ./registrar.nix top;
    kubernetes-enrollment-reader = lib.modules.importApply ./reader.nix top;
  };
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-enrollment = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-enrollment" ''
        ^nix flake update nixpkgs
      '';
    };
  };
}
