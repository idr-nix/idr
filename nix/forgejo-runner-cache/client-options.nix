top: {lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  key = toString ./client-options.nix;
  options.idr.forgejo-runner-cache-client = mkOption {
    default = {};
    description = "Forgejo Actions caches available to the runner by grant name.";
    type = types.attrsOf (types.submodule {
      options = {
        url = mkOption {
          type = types.str;
          readOnly = true;
          description = "Cache server URL for the runner's cache.external_server.";
        };
        secret = mkOption {
          type = top.idr-lib.types.secret;
          readOnly = true;
          description = "Runtime secret shared by all runners using this cache server.";
        };
      };
    });
  };
}
