{
  top,
  name,
  client,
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
  password = config.idr.secrets.${key};
  reload = cfg.onChange == "reload";
  credentials = top.idr-lib.loginCredentials pkgs "${password.source.identity}-credentials" client.activeUser password;
  query = lib.concatStringsSep "&" (lib.mapAttrsToList (k: v: "${lib.escapeURL k}=${lib.escapeURL (
      if lib.isBool v
      then lib.boolToString v
      else toString v
    )}")
    cfg.options);
in {
  _class = "service";
  key = "${toString ./client.nix}#${id}#${name}";
  imports = [peer (lib.modules.importApply ./client-options.nix top)];
  config = {
    assertions = [
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "MongoDB client ${name} belongs to ${client.meshId}.";
      }
    ];
    idr.mesh.srv.${id}."_mongodb._tcp.seed" = port;
    idr.secrets.${key} = top.idr-lib.secretSourceOf client.passwords.${client.activeUser};
    idr.secrets-used = [password] ++ lib.optional reload credentials;
    idr.secrets-restarts = lib.mkIf (!reload) [password.restartTarget];
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotation != null) [client.activeUser];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group] ++ lib.optional reload credentials.group;
    idr.mongodb-client.${name} = {
      host = "seed.${id}.mesh";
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
      url = "mongodb+srv://${cfg.host}/${lib.escapeURL cfg.database}?${query}";
    };
  };
}
