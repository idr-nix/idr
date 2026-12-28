{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.rspamd-kumomta;
in {
  _class = "service";

  options.idr.rspamd-kumomta = {
    # Read-only, so that evaluation refuses a second kumomtaModule.
    client = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      description = "Name of the Rspamd client that scans this service's mail.";
    };
    timeout = mkOption {
      type = types.strMatching "[1-9][0-9]*(ms|s|m)";
      default = "15s";
      description = "Time limit for a whole scan request, in milliseconds, seconds or minutes, such as `500ms` or `15s`. A message whose scan takes longer gets a temporary rejection.";
    };
  };

  config.idr.kumomta.policy = lib.mkBefore ''
    do
      local url = ${builtins.toJSON config.idr.rspamd-client.${cfg.client}.url}
      local timeout = ${builtins.toJSON cfg.timeout}
    ${builtins.readFile ./kumomta.lua}
    end
  '';
}
