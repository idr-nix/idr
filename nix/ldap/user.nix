top: {
  name,
  config,
  lib,
  ...
}: {
  options = {
    uid = lib.mkOption {
      type = lib.types.str;
      default = name;
      defaultText = "<name>";
      description = "LDAP user name.";
    };
    firstName = lib.mkOption {
      type = lib.types.str;
      description = "Given name.";
    };
    lastName = lib.mkOption {
      type = lib.types.str;
      description = "Family name.";
    };
    mail = lib.mkOption {
      type = lib.types.str;
      description = "Email address.";
    };
    sshPublicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "SSH public key published in the directory.";
    };
    agePublicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Age public key published in the directory.";
    };
    uidNumber = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = null;
      description = "POSIX user ID; omit for a non-POSIX account.";
    };
    gidNumber = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = config.uidNumber;
      defaultText = lib.literalExpression "config.uidNumber";
      description = "POSIX primary group ID.";
    };
    initialPasswordHash = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Literal initial password hash. A new value requires a password change at the next login. Ignored while passwordHashes is nonempty.";
    };
    passwordHashes = lib.mkOption {
      type = lib.types.listOf top.idr-lib.types.secret;
      default = [];
      description = "Fixed password hashes accepted for binds. Any nonempty list disables user password changes and overrides initialPasswordHash.";
    };
    groups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Directory groups this user belongs to.";
    };
  };
}
