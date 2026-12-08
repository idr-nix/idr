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
    description = "What a body above its limit gets: `Reject` refuses it, for which the proxy buffers it whole, and `ProcessPartial` inspects it up to the limit and passes all of it on. Rejects in block mode and inspects in part in detect mode when null.";
  };
in {
  revision = value: builtins.hashString "sha256" (builtins.toJSON value);

  failOpen = p: (p.failureMode or null) == "open" || ((p.failureMode or null) == null && p.mode == "detect");
  partial = p: field: let
    action = p."${field}LimitAction" or null;
  in
    action == "ProcessPartial" || (action == null && p.mode == "detect");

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
      files = mkOption {
        type = types.attrsOf types.pathInStore;
        default = {};
        description = "Rule files and the data that their rules read, by their paths in the policy. A rule file is named `*.conf` and loaded with `Include` in beforeCRS, afterCRS or another rule file. It names its data and further rule files relative to itself.";
      };
      requestBodyLimit = limit "The most of a request body that the policy inspects, in bytes; 1 MiB when null.";
      responseBodyLimit = limit "The most of a response body that the policy inspects, in bytes; 1 MiB when null.";
      requestBodyLimitAction = action;
      responseBodyLimitAction = action;
      failureMode = mkOption {
        type = types.nullOr (types.enum ["open" "closed"]);
        default = null;
        description = "Whether the gateway passes traffic on (`open`) or refuses it (`closed`) while the processor does not answer. Open in detect mode and closed in block mode when null.";
      };
      requestBody = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Buffer and inspect HTTP request bodies, up to requestBodyLimit.";
      };
      responseBody = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Buffer and inspect HTTP response bodies, up to responseBodyLimit. Leave disabled for streaming responses.";
      };
    };
  };
}
