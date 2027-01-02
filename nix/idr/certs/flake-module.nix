top: {
  config,
  lib,
  self,
  ...
}: let
  plan = import ./plan.nix {
    inherit lib self;
    inherit (top) idr-lib;
    inherit (config.idr) secrets;
  };
  project = config.idr.projectName or "idr";
in {
  options.idr.secrets = lib.mkOption {
    description = "Project-wide secret declarations, including shared credentials issued in the owning checkout. Machines provide just the references they consume.";
    type = lib.types.lazyAttrsOf (top.idr-lib.types.secretNamed lib.id);
    default = {};
  };

  config.perSystem = {pkgs, ...}: let
    update = import ./package.nix {
      inherit pkgs;
      certs = plan.certificates;
      labRoot =
        if top.idr-lib.lab.enable
        then {
          certificate = top.idr-lib.lab.root.caCert;
          key = "${top.idr-lib.lab.files.rootKey}";
        }
        else null;
    };
    command = "${update}/bin/idr-update-certs";
    locked = pkgs.writers.writeNuBin "idr-update-certs" ''
      const name = "idr-update-certs"
      const tool = "${command}"
      source ${../../scripts}/idr-rotation.nu
    '';
  in {
    devshells.default = {
      env = [
        {
          name = "IDR_GEN_PROJECT";
          value = project;
        }
        {
          name = "IDR_GENERATORS_FILE";
          value = pkgs.writers.writeJSON "idr-generators.json" plan.rules;
        }
        {
          name = "IDR_UPDATE_CERTS";
          value = command;
        }
      ];
      commands = [
        {
          name = "idr-update-certs";
          package = locked;
          help = "Issue due certificates and save them in SOPS";
        }
      ];
      devshell.startup.idr-generate-secrets = lib.mkIf (plan.rules != []) {
        deps = ["idr-sops-write-rotation-metadata"];
        text = ''
          if [ -w "$PRJ_ROOT" ] && [ -z "''${CI:-}" ]; then
            idr-rotate-keys --initialize
          fi
        '';
      };
    };
  };
}
