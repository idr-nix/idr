{
  top,
  name,
  client,
  server,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  secretName = "mariadb-${name}";
  local = client.meshId == null;
  endpoint =
    if local
    then "local-${server.unit}"
    else server.id;
  source = client.logins.${client.activeUser}.password;
  password = config.idr.secrets.${secretName};
  reload = config.idr.mariadb-client.${name}.onChange == "reload";
  identity =
    if local
    then "svc-${config.systemd.unitName}--${secretName}"
    else password.source.identity;
  credentials = top.idr-lib.loginCredentials pkgs "${identity}-credentials" client.activeUser password;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) server.peer;

  config = {
    assertions = [
      {
        assertion = local || (client.psk ? source && source ? source);
        message = "idr.mariadb.clients.${name}.module needs a psk and a password that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "idr.mariadb.clients.${name}.module is for the service with the mesh ID ${toString client.meshId}.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "The local MariaDB client ${name} must share the server's network namespace. Set idr.network.join.";
      }
    ];

    idr.mariadb-client.${name} = {
      # MariaDB clients take the name localhost as a request for a Unix socket.
      host =
        if local
        then "127.0.0.1"
        else "${server.id}.mesh";
      inherit (server) port galera;
      user = client.activeUser;
      inherit password;
      passwordFile = toString password.path;
      credentials =
        if reload
        then credentials
        else null;
      databases = lib.attrNames client.databases;
    };

    idr.secrets.${secretName} =
      if local
      then source
      else top.idr-lib.secretSourceOf source;
    idr.secrets-used = [password] ++ lib.optional reload credentials;
    idr.secrets-restarts = lib.mkIf (!reload) [password.restartTarget];
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotation != null) [client.activeUser];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group] ++ lib.optional reload credentials.group;
  };
}
