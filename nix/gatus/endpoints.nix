top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top) idr-lib;
  inherit
    (idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [idr-lib.types.settingsSecret];
    })
    json
    ;
  source = secret:
    if secret ? source
    then idr-lib.secretSourceOf secret
    else throw "A secret exported in idr.gatus-endpoints needs a source that the monitor's machine can read.";
  recipients = endpoint:
    idr-lib.secretSopsFiles
    (idr-lib.secretSettings {
      pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
      name = "gatus-endpoint";
      inherit (endpoint) settings;
    }).secrets;
in {
  _class = "service";
  key = toString ./endpoints.nix;
  options.idr.gatus-endpoints = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        settings = mkOption {
          type = types.lazyAttrsOf json;
          description = "One Gatus endpoint, with its attribute name as the default display name.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import this module on a Gatus service to add the check. Grant network access separately.";
        };
      };
      config = {
        settings.name = lib.mkDefault name;
        module.idr.gatus.settings.endpoints = [(idr-lib.mapSettingsSecrets source config.settings)];
      };
    }));
    default = {};
    description = "Gatus checks offered by this application to status monitors.";
  };
  config = lib.optionalAttrs (options ? idr.secrets-recipients) {
    idr.secrets-recipients = lib.concatMap recipients (lib.attrValues config.idr.gatus-endpoints);
  };
}
