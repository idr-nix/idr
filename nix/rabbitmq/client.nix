# A service that connects to a RabbitMQ broker as one of its clients: it
# peers with the broker on the mesh and gets the client's password as a
# secret of its own.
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
  credentials = top.idr-lib.loginCredentials pkgs "${password.source.identity}-credentials" client.user password;
  password = config.idr.secrets."rabbitmq-${name}";
in {
  _class = "service";
  key = "${toString ./client.nix}#${broker.id}#${name}";

  imports = [
    (lib.modules.importApply ./client-options.nix top)
    broker.peer
  ];

  config = {
    assertions = [
      {
        assertion = client.psk ? source && client.password ? source;
        message = "idr.rabbitmq.clients.${name}.module needs a psk and a password that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "idr.rabbitmq.clients.${name}.module is for the service with the mesh ID ${client.meshId}, not ${config.idr.mesh.id}.";
      }
    ];

    idr.rabbitmq-client.${name} = {
      host = "${broker.id}.mesh";
      inherit (broker) port tlsPort;
      inherit (client) user;
      inherit password;
      credentials =
        if reload
        then credentials
        else null;
    };

    idr.secrets."rabbitmq-${name}" = top.idr-lib.secretSourceOf client.password;
    idr.secrets-used = lib.optional reload credentials;
    idr.secrets-restarts = lib.optional (!reload) password.restartTarget;
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotating) [client.user];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group] ++ lib.optional reload credentials.group;
  };
}
