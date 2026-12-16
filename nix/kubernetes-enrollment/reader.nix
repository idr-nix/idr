top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.kubernetes-enrollment-reader;
  c = import ./common.nix {inherit top lib cfg systemdPackage;};
in {
  _class = "service";
  key = toString ./reader.nix;
  options.idr.kubernetes-enrollment-reader =
    c.options
    // {
      bindingCommand = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        readOnly = true;
        description = "Command to retrieve an active binding for the appended canonical Node name.";
      };
    };
  config = {
    assertions = [
      {
        assertion = c.secrets != [];
        message = "The enrollment reader needs its own API identity.";
      }
    ];
    idr.secrets-used = c.secrets;
    systemd.service.serviceConfig.SupplementaryGroups = lib.unique (map (s: s.group) c.secrets);
    idr.kubernetes-enrollment-reader = {
      bindingCommand = [c.program "binding" (toString (c.pkgs.writeText "reader.json" (builtins.toJSON c.settings)))];
      resources = c.grant cfg.namespace "idr:worker-binding-reader" [(c.ledger ["get"])];
    };
  };
}
