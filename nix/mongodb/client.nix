{
  top,
  name,
  client,
  namespace,
  unit,
  id,
  peer,
  replicaSet,
  tls,
  port,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.mongodb-client.${name};
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  key = "mongodb-${name}";
  local = client.meshId == null;
  endpoint =
    if local
    then "local-${unit}"
    else id;
  password = config.idr.secrets.${key};
  reload = cfg.onChange == "reload";
  identity =
    if local
    then "svc-${config.systemd.unitName}--${key}"
    else password.source.identity;
  credentials = top.idr-lib.loginCredentials pkgs "${identity}-credentials" client.activeUser password;
  query = lib.concatStringsSep "&" (lib.mapAttrsToList (k: v: "${lib.escapeURL k}=${lib.escapeURL (
      if lib.isBool v
      then lib.boolToString v
      else toString v
    )}")
    cfg.options);
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports =
    [(lib.modules.importApply ./client-options.nix top)]
    ++ lib.optionals (!local) [
      peer
      {idr.mesh.srv.${id}."_mongodb._tcp.seed" = port;}
    ];
  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "MongoDB client ${name} needs the application's declared mesh ID enabled.";
      }
      {
        assertion = !local || config.idr.network.namespace == namespace;
        message = "Local MongoDB client ${name} must join the server's network namespace with idr.network.join.";
      }
    ];
    idr.secrets.${key} =
      if local
      then client.passwords.${client.activeUser}
      else top.idr-lib.secretSourceOf client.passwords.${client.activeUser};
    idr.secrets-used = [password] ++ lib.optional reload credentials;
    idr.secrets-restarts = lib.mkIf (!reload) [password.restartTarget];
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotation != null) [client.activeUser];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group] ++ lib.optional reload credentials.group;
    idr.mongodb-client.${name} = {
      host =
        if local
        then "127.0.0.1"
        else "seed.${id}.mesh";
      inherit password replicaSet;
      credentials =
        if reload
        then credentials
        else null;
      inherit (client) database;
      user = client.activeUser;
      options =
        {
          inherit tls;
          authSource = "admin";
        }
        // lib.optionalAttrs (replicaSet != null) {inherit replicaSet;};
      url = let
        server =
          if local
          then "mongodb://${cfg.host}:${toString port}"
          else "mongodb+srv://${cfg.host}";
      in "${server}/${lib.escapeURL cfg.database}?${query}";
    };
  };
}
