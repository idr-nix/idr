{
  top,
  name,
  meshId,
  namespace,
  server,
}: {
  config,
  lib,
  ...
}: let
  local = meshId == null;
  endpoint =
    if local
    then "local-${server.unit}"
    else server.id;
  host =
    if local
    then "localhost"
    else "${server.id}.mesh";
  inherit (config.idr.temporal-client.${name}) tokenFile;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) server.peer;

  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == meshId);
        message = "Enable the declared application mesh ID for idr.temporal.clients.${name}.module.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "Temporal client ${name} must share the server's network namespace via idr.network.join or configure meshId and psk.";
      }
    ];
    idr.temporal-client.${name} = {
      inherit host;
      inherit (server) port;
      address = "${host}:${toString server.port}";
      namespace = lib.mkDefault namespace;
    };
    idr.secrets-used = lib.optional (tokenFile != null) tokenFile;
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (tokenFile != null) tokenFile.group;
  };
}
