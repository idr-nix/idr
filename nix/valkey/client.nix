# An application's service as a client of a Valkey service: its mesh peer,
# with the first password as a secret of its own, and where to connect.
{
  top,
  name,
  client,
  valkey,
}: {
  config,
  lib,
  ...
}: let
  first = lib.head client.passwords;
  carried = client.passwords != [] && first ? source;
  password =
    if carried
    then config.idr.secrets."valkey-${name}"
    else null;
in {
  _class = "service";
  key = "${toString ./client.nix}#${valkey.id}#${name}";
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    valkey.peerModule
  ];

  config = {
    assertions = [
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "idr.valkey.clients.${name}.module of Valkey service ${valkey.id} is for the service ${client.meshId}, not ${config.idr.mesh.id}.";
      }
      {
        assertion = client.passwords == [] || carried;
        message = "idr.valkey.clients.${name}.module of Valkey service ${valkey.id} needs a first password that carries its source, as the secrets of idr.secrets do: the application's machine provides it too.";
      }
    ];

    idr.secrets = lib.mkIf carried {"valkey-${name}" = top.idr-lib.secretSourceOf first;};

    idr.valkey-client.${name} = {
      host = "${valkey.id}.mesh";
      inherit (valkey) port tlsPort cluster;
      sentinel =
        if valkey.sentinelPort != null
        then {
          port = valkey.sentinelPort;
          primaryName = "valkey";
        }
        else null;
      user = name;
      inherit password;
    };

    idr.secrets-restarts = lib.optional carried password.restartTarget;
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional carried password.group;
  };
}
