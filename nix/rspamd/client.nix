{
  name,
  endpoint,
  meshId,
  server,
}: {
  config,
  lib,
  ...
}: let
  local = meshId == null;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [./client-options.nix] ++ lib.optional (!local) server.peer;

  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == meshId);
        message = "idr.rspamd.clients.${name}.module requires the application's declared mesh identity to be enabled.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "The local Rspamd client ${name} must share the server's network namespace. Set idr.network.join.";
      }
    ];

    idr.rspamd-client.${name} = {
      host =
        if local
        then "localhost"
        else "${server.id}.mesh";
      inherit (server) port;
    };
  };
}
