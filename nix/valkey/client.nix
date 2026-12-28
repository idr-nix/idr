# A local or mesh client's endpoint and first password.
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
  local = client.meshId == null;
  endpoint =
    if local
    then "local-${valkey.unit}"
    else valkey.id;
  first = lib.head client.passwords;
  carried = !local && client.passwords != [] && first ? source;
  password =
    if carried
    then config.idr.secrets."valkey-${name}"
    else if local && client.passwords != []
    then first
    else null;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) valkey.peerModule;

  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "idr.valkey.clients.${name}.module of Valkey service ${endpoint} is for the service ${toString client.meshId} on the mesh.";
      }
      {
        assertion = local || client.passwords == [] || carried;
        message = "idr.valkey.clients.${name}.module of Valkey service ${endpoint} needs a first password that carries its source, as the secrets of idr.secrets do: the application's machine provides it too.";
      }
      {
        assertion = !local || config.idr.network.namespace == valkey.namespace;
        message = "The local Valkey client ${name} must share the server's network namespace. Set idr.network.join.";
      }
    ];

    idr.secrets = lib.mkIf carried {"valkey-${name}" = top.idr-lib.secretSourceOf first;};

    idr.valkey-client.${name} = {
      host =
        if local
        then "localhost"
        else "${valkey.id}.mesh";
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

    idr.secrets-used = lib.optional (local && password != null) password;
    idr.secrets-restarts = lib.optional (password != null) password.restartTarget;
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (password != null) password.group;
  };
}
