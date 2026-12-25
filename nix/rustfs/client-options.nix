# What a service learns of the RustFS services that it uses.
top: {lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.rustfs-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        endpoint = mkOption {
          type = types.str;
          readOnly = true;
          description = "URL of the S3 API on the mesh, which resolves to the members that serve.";
        };
        host = mkOption {
          type = types.str;
          readOnly = true;
          description = "The service's mesh name.";
        };
        port = mkOption {
          type = types.port;
          readOnly = true;
          description = "The port of the S3 API.";
        };
        region = mkOption {
          type = types.str;
          readOnly = true;
          description = "The region that requests are signed for.";
        };
        accessKey = mkOption {
          type = types.str;
          readOnly = true;
          description = "The client's access key.";
        };
        secretKey = mkOption {
          type = top.idr-lib.types.secret;
          readOnly = true;
          description = "The secret with the access key's secret key, which the service's main unit reads.";
        };
        environment = mkOption {
          type = types.attrsOf types.str;
          readOnly = true;
          description = "`AWS_ENDPOINT_URL`, `AWS_REGION` and `AWS_ACCESS_KEY_ID`, as AWS's SDKs and command line read them. The secret key is not among them.";
        };
      };
    });
    default = {};
    description = "The RustFS services that the service uses, by the names of its clients in them.";
  };
}
