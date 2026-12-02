{lib}: {
  revision = value: builtins.hashString "sha256" (builtins.toJSON value);

  type = lib.types.submodule {
    options = {
      mode = lib.mkOption {
        type = lib.types.enum ["detect" "block"];
        default = "detect";
        description = "Log rule matches in detect mode and enforce disruptive actions in block mode.";
      };
      crs = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Load the OWASP Core Rule Set bundled with the processor.";
      };
      beforeCRS = lib.mkOption {
        type = lib.types.listOf lib.types.lines;
        default = [];
        description = "SecLang directives to read in order before loading the Core Rule Set.";
      };
      afterCRS = lib.mkOption {
        type = lib.types.listOf lib.types.lines;
        default = [];
        description = "SecLang directives to read in order after the Core Rule Set, including rule exclusions.";
      };
      requestBody = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Inspect buffered HTTP request bodies up to 1 MiB.";
      };
      responseBody = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Buffer and inspect HTTP response bodies up to 1 MiB. Leave disabled for streaming responses.";
      };
    };
  };
}
