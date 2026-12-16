{lib}: let
  inherit (lib) mkOption types;
  limit = description:
    mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      inherit description;
    };
  action = mkOption {
    type = types.nullOr (types.enum ["Reject" "ProcessPartial"]);
    default = null;
    description = "For bodies above the limit, `Reject` buffers the whole body and refuses it. `ProcessPartial` inspects the prefix and passes the whole body on. A null value selects `Reject` in block mode and `ProcessPartial` in detect mode.";
  };
in
  types.submodule {
    options = {
      mode = mkOption {
        type = types.enum ["detect" "block"];
        default = "detect";
        description = "Log rule matches in detect mode and enforce disruptive actions in block mode.";
      };
      crs = mkOption {
        type = types.bool;
        default = true;
        description = "Load the OWASP Core Rule Set bundled with the processor.";
      };
      beforeCRS = mkOption {
        type = types.listOf types.lines;
        default = [];
        description = "SecLang directives to read in order before loading the Core Rule Set.";
      };
      afterCRS = mkOption {
        type = types.listOf types.lines;
        default = [];
        description = "SecLang directives to read in order after the Core Rule Set, including rule exclusions.";
      };
      files = mkOption {
        type = types.attrsOf types.pathInStore;
        default = {};
        description = "Rule files and the data that their rules read, by their paths in the policy. A rule file is named `*.conf` and loaded with `Include` in beforeCRS, afterCRS or another rule file. It names its data and further rule files relative to itself.";
      };
      requestBodyLimit = limit "Maximum request body size to inspect in bytes. A null value selects 1 MiB.";
      responseBodyLimit = limit "Maximum response body size to inspect in bytes. A null value selects 1 MiB.";
      requestBodyLimitAction = action;
      responseBodyLimitAction = action;
      failureMode = mkOption {
        type = types.nullOr (types.enum ["open" "closed"]);
        default = null;
        description = "Whether the gateway passes traffic on (`open`) or refuses it (`closed`) while the processor does not answer. Open in detect mode and closed in block mode when null.";
      };
      requestBody = mkOption {
        type = types.bool;
        default = true;
        description = "Buffer and inspect HTTP request bodies, up to requestBodyLimit.";
      };
      responseBody = mkOption {
        type = types.bool;
        default = false;
        description = "Buffer and inspect HTTP response bodies, up to responseBodyLimit. Leave disabled for streaming responses.";
      };
    };
  }
