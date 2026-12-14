{
  lib,
  instance,
}: let
  escapeDN =
    lib.replaceStrings
    ["\\" "," "+" "\"" "<" ">" ";" "=" "#" " " "\r" "\n" "\t"]
    ["\\5c" "\\2c" "\\2b" "\\22" "\\3c" "\\3e" "\\3b" "\\3d" "\\23" "\\20" "\\0d" "\\0a" "\\09"];
  labels = lib.splitString "." instance.domain;
  suffix = lib.concatMapStringsSep "," (label: "dc=${label}") labels;
  bindDN = name: "cn=${escapeDN name},ou=services,${suffix}";
  userDN = user: "uid=${escapeDN user.uid},ou=users,${suffix}";
  groupDN = group: "cn=${escapeDN group},ou=groups,${suffix}";
  users = lib.attrValues instance.users;
  groups = lib.groupBy (member: member.group) (lib.concatMap (user:
    map (group: {inherit group user;}) (lib.unique user.groups))
  users);
  # The same declaration on different hosts must have the same credential
  # names even when the machine-local secret paths differ.
  mutable = user: user.passwordHashes == [] && user.initialPasswordHash != null;
  credentials = kind: dn: values:
    lib.listToAttrs (lib.imap0 (index: secret:
      lib.nameValuePair "${kind}-${builtins.hashString "sha256" dn}-${toString index}" secret)
    values);
  person = user: credentials "hash" (userDN user) user.passwordHashes;
  reader = name: client: credentials "password" (bindDN name) client.passwords;
in {
  inherit suffix bindDN;
  mutable = lib.any mutable users;
  secrets = lib.foldl' (a: b: a // b) {} (map person users ++ lib.mapAttrsToList reader instance.clients);
  entries =
    [
      {
        dn = suffix;
        objectClass = ["dcObject" "organization" "top"];
        dc = lib.head labels;
        o = instance.domain;
      }
      {
        dn = "ou=users,${suffix}";
        objectClass = ["organizationalUnit" "top"];
        ou = "users";
      }
      {
        dn = "ou=groups,${suffix}";
        objectClass = ["organizationalUnit" "top"];
        ou = "groups";
      }
      {
        dn = "cn=policy,${suffix}";
        objectClass = ["organizationalRole" "pwdPolicy"];
        cn = "policy";
        pwdAttribute = "userPassword";
        pwdMustChange = "TRUE";
        pwdSafeModify = "TRUE";
        pwdInHistory = "1";
      }
      {
        dn = "ou=services,${suffix}";
        objectClass = ["organizationalUnit" "top"];
        ou = "services";
      }
    ]
    ++ lib.mapAttrsToList (name: client: {
      dn = bindDN name;
      objectClass = ["organizationalRole" "simpleSecurityObject" "top"];
      cn = name;
      userPassword = lib.attrNames (reader name client);
    })
    instance.clients
    ++ lib.concatMap (user:
      lib.optional (user.gidNumber != null) {
        dn = groupDN user.uid;
        objectClass = ["top" "posixGroup"];
        gidNumber = toString user.gidNumber;
        cn = user.uid;
      }
      ++ [
        ({
            dn = userDN user;
            objectClass =
              ["inetOrgPerson" "person" "top"]
              ++ lib.optional (user.uidNumber != null && user.gidNumber != null) "posixAccount"
              ++ lib.optional (mutable user) "idrPasswordAccount"
              ++ lib.optional (user.sshPublicKey != null) "ldapPublicKey"
              ++ lib.optional (user.agePublicKey != null) "agePublicKeyObject";
            userPassword = lib.attrNames (person user);
            cn = user.firstName;
            sn = user.lastName;
            inherit (user) mail uid;
            memberOf = map groupDN (lib.unique user.groups);
          }
          // lib.optionalAttrs (mutable user) {inherit (user) initialPasswordHash;}
          // lib.optionalAttrs (user.uidNumber != null && user.gidNumber != null) {
            homeDirectory = "/home/${user.uid}";
            uidNumber = toString user.uidNumber;
            gidNumber = toString user.gidNumber;
          }
          // lib.optionalAttrs (user.sshPublicKey != null) {inherit (user) sshPublicKey;}
          // lib.optionalAttrs (user.agePublicKey != null) {inherit (user) agePublicKey;})
      ])
    users
    ++ lib.mapAttrsToList (group: members: {
      dn = groupDN group;
      objectClass = ["groupOfUniqueNames" "top"];
      cn = group;
      uniqueMember = map (member: userDN member.user) members;
    })
    groups;
}
