{
  top,
  name,
  client,
  id,
  peer,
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
  host = "${id}.mesh";
  field = type: description:
    lib.mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = "${toString ./client.nix}#${id}#${name}";
  imports = [peer];
  options.idr.ldap-client.${name} = {
    host = field lib.types.str "Mesh DNS name of the directory.";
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
        assertion = config.idr.mesh.id == client.meshId;
        message = "The LDAP client ${name} of ${id} requires the service ID ${client.meshId}.";
      }
    ];
    idr.secrets."ldap-${name}" =
      if first ? source
      then top.idr-lib.secretSourceOf first
      else throw "The first password of LDAP client ${name} must carry its secret source.";
    idr.ldap-client.${name} = {
      inherit host port bindDN baseDN password passwordChanges;
      address = "ldap://${host}:${toString port}";
    };
    idr.secrets-restarts = [password.restartTarget];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group];
  };
}
