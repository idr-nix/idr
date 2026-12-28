{
  top,
  name,
  meshId,
  activeUser,
  rotating,
  password,
  server,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  local = meshId == null;
  endpoint =
    if local
    then "local-${server.unit}"
    else server.id;
  secret = "nats-${name}";
  key =
    if local
    then password
    else config.idr.secrets.${secret};
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  reload = config.idr.nats-client.${name}.onChange == "reload";
  credentials = top.idr-lib.loginCredentials pkgs "svc-${config.systemd.unitName}--${secret}-credentials" activeUser key;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) server.peer;
  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == meshId);
        message = "Enable the declared application mesh ID for idr.nats.clients.${name}.module.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "NATS client ${name} must share the server's namespace via idr.network.join or configure meshId and psk.";
      }
      {
        assertion = local || password == null || password ? source;
        message = "A mesh client of idr.nats.clients.${name}.module needs the active password's source on its machine.";
      }
      {
        assertion = !reload || password != null;
        message = "NATS client ${name} needs a login to reload credentials.";
      }
    ];
    idr.nats-client.${name} = {
      host =
        if local
        then "localhost"
        else "${server.id}.mesh";
      inherit (server) port;
      user = activeUser;
      credentials =
        if reload && password != null
        then credentials
        else null;
      password =
        if password == null
        then null
        else key;
    };
    idr.secrets = lib.mkIf (!local && password != null) {${secret} = top.idr-lib.secretSourceOf password;};
    idr.secrets-used = lib.optional (password != null) (
      if reload
      then credentials
      else key
    );
    idr.secrets-restarts = lib.optional (!reload && password != null) key.restartTarget;
    idr.secrets-reloads = lib.mkIf (reload && password != null) [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && rotating) [activeUser];
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (password != null) (
      if reload
      then credentials.group
      else key.group
    );
  };
}
