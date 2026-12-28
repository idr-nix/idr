# The broker sends a mesh client only its secret source. A local client
# can use the same password file as the broker.
{
  top,
  name,
  client,
  broker,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  reload = config.idr.rabbitmq-client.${name}.onChange == "reload";
  identity =
    if local
    then "svc-${config.systemd.unitName}--rabbitmq-${name}"
    else password.source.identity;
  credentials = top.idr-lib.loginCredentials pkgs "${identity}-credentials" client.user password;
  password = config.idr.secrets."rabbitmq-${name}";
  local = client.meshId == null;
  endpoint =
    if local
    then "local-${broker.unit}"
    else broker.id;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";

  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) broker.peer;

  config = {
    assertions = [
      {
        assertion = local || (client.psk ? source && client.password ? source);
        message = "idr.rabbitmq.clients.${name}.module needs a psk and a password that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "idr.rabbitmq.clients.${name}.module is for the service with the mesh ID ${toString client.meshId}.";
      }
      {
        assertion = !local || config.idr.network.namespace == broker.namespace;
        message = "The local RabbitMQ client ${name} must share the broker's network namespace. Set idr.network.join.";
      }
    ];

    idr.rabbitmq-client.${name} = {
      host =
        if local
        then "localhost"
        else "${broker.id}.mesh";
      inherit (broker) port tlsPort;
      inherit (client) user;
      inherit password;
      credentials =
        if reload
        then credentials
        else null;
    };

    idr.secrets."rabbitmq-${name}" =
      if local
      then client.password
      else top.idr-lib.secretSourceOf client.password;
    idr.secrets-used = lib.optional reload credentials;
    idr.secrets-restarts = lib.optional (!reload) password.restartTarget;
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotating) [client.user];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group] ++ lib.optional reload credentials.group;
  };
}
