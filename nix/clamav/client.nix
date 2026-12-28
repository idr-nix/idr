{lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";

  options.idr.clamav-client = mkOption {
    default = {};
    description = "ClamAV services available to this application through imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = mkOption {
          type = types.strMatching "[0-9a-f]{12}[.]mesh";
          readOnly = true;
          description = "Mesh DNS name of the ready ClamAV instances.";
        };
        port = mkOption {
          type = types.port;
          readOnly = true;
          description = "TCP port of the ClamAV daemon.";
        };
      };
    });
  };
}
