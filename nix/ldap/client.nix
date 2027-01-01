{
  top,
  name,
  client,
  server,
  port,
  bindDN,
  baseDN,
  passwordChanges,
}: {
  config,
  lib,
  ...
}: let
  first = lib.head client.passwords;
  password = config.idr.secrets."ldap-${name}";
  local = client.meshId == null;
  host =
    if local
    then "localhost"
    else "${server.id}.mesh";
  field = type: description:
    lib.mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = "${toString ./client.nix}#${
    if local
    then server.unit
    else server.id
  }#${name}";
  imports = lib.optional (!local) server.peer;
  options.idr.ldap-client.${name} = {
    host = field lib.types.str "Host name of the directory.";
    port = field lib.types.port "LDAP port.";
    address = field lib.types.str "LDAP URL of the directory.";
    bindDN = field lib.types.str "Reader's distinguished name.";
    baseDN = field lib.types.str "Directory search base.";
    passwordChanges = field lib.types.bool "Whether the client must enforce initial password changes.";
    password = field top.idr-lib.types.secret "Reader's bind password on this machine.";
  };
  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "The LDAP client ${name} of ${server.unit} requires the declared mesh identity to be enabled.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "The local LDAP client ${name} must share the directory's network namespace. Set idr.network.join.";
      }
    ];
    idr.secrets."ldap-${name}" =
      if local
      then first
      else if first ? source
      then top.idr-lib.secretSourceOf first
      else throw "The first password of LDAP client ${name} must carry its secret source.";
    idr.ldap-client.${name} = {
      inherit host port bindDN baseDN password passwordChanges;
      address = "ldap://${host}:${toString port}";
    };
    idr.mesh.peers = lib.optionalAttrs (!local) {${server.id}.dependency = lib.mkDefault true;};
    idr.secrets-restarts = [password.restartTarget];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group];
  };
}
