{
  top,
  name,
  client,
  server,
}: {
  config,
  lib,
  ...
}: let
  apiKey = config.idr.secrets."weaviate-${name}";
  inherit (config.idr.weaviate-client.${name}) onChange;
  local = client.meshId == null;
  key =
    if local
    then client.key
    else top.idr-lib.secretSourceOf client.key;
  endpoint =
    if local
    then "local-${server.unit}"
    else server.id;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) server.peer;

  config = {
    assertions = [
      {
        assertion = local || client.key ? source;
        message = "A mesh client of idr.weaviate.clients.${name}.module needs the active API key's source on its machine.";
      }
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "idr.weaviate.clients.${name}.module requires the application's declared mesh identity to be enabled.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "The local Weaviate client ${name} must share the server's network namespace. Set idr.network.join.";
      }
    ];

    idr.weaviate-client.${name} = {
      host =
        if local
        then "localhost"
        else "${server.id}.mesh";
      inherit (server) port grpcPort;
      inherit apiKey;
    };
    # A local key switch can change its file name and group. A running
    # application needs the same file and group across that change.
    idr.secrets."weaviate-${name}" =
      if local && onChange != "restart"
      then {
        secrets.KEY = key;
        template = "$KEY";
      }
      else key;
    idr.secrets-restarts = lib.optional (onChange == "restart") apiKey.restartTarget;
    idr.secrets-reloads = lib.optional (onChange == "reload") apiKey.reloadTarget;
    systemd.service.serviceConfig.SupplementaryGroups = [apiKey.group];
  };
}
