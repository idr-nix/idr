top: {lib, ...}: let
  inherit (lib) mkOption types;
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./signer-options.nix;
  options.idr.imgproxy-signer = mkOption {
    default = {};
    description = "Signing credentials imported from imgproxy services.";
    type = types.attrsOf (types.submodule {
      options = {
        baseUrl = output types.str "URL to which the application appends the signature and signed path.";
        key = output top.idr-lib.types.secret "Current signing key as a hex string.";
        salt = output top.idr-lib.types.secret "Current signing salt as a hex string.";
        onChange = mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "How the main application unit picks up new signing files. Use reload when it rereads both files together on reload.";
        };
      };
    });
  };
}
