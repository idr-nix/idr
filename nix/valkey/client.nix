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
  own = config.idr.valkey-client.${name};
  reload = own.onChange == "reload";
  proxied = own.primaryProxy.enable;
  # Another local password can have another file and group. A running
  # application needs the same ones when that password becomes the first.
  steady = top.idr-lib.secretFrom "svc-${config.systemd.unitName}--valkey-${name}" {
    secrets.PASSWORD = first;
    template = "$PASSWORD";
  };
  password =
    if carried
    then config.idr.secrets."valkey-${name}"
    else if !local || client.passwords == []
    then null
    else if reload || proxied
    then steady
    else first;
  consumed =
    if proxied
    then own.primaryProxy.localPassword
    else password;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports =
    [
      (lib.modules.importApply ./client-options.nix top)
      (lib.modules.importApply ./primary-proxy.nix {inherit top name valkey;})
    ]
    ++ lib.optional (!local) valkey.peerModule;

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

    # A write needs the primary, which can be the member that is not ready.
    idr.mesh.peers = lib.optionalAttrs (!local) {${valkey.id}.dependency = lib.mkDefault true;};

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
    idr.secrets-restarts = lib.optional (!reload && consumed != null) consumed.restartTarget;
    idr.secrets-reloads = lib.mkIf (reload && consumed != null) [consumed.reloadTarget];
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (consumed != null) consumed.group;
  };
}
