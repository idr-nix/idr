# etcd users and roles for the mesh agents of the given machines in one of
# their `idr.mesh.etcd` clusters. Each machine gets its own user and role:
# read and write on the services it declares in the cluster, and read on their
# peers. Passwords come from the machines' SOPS sources.
{lib}: cluster: nixosConfigurations: let
  member = machine: (machine.config.idr.mesh.enable or false) && machine.config.idr.mesh.etcd ? ${cluster};
  access = map (machine: machine.config.idr.mesh.etcd.${cluster}.access) (
    lib.filter member (lib.attrValues nixosConfigurations)
  );
  users = map (machine: machine.user) access;
  groups = lib.attrValues (lib.groupBy (m: m.ipv6Prefix) access);
  signed = lib.filter (machine: machine ? signed) access;
  ids = map (machine: machine.signed.grant.machine) signed;
  permission = machine: kind: service: {
    target = "/idr/mesh/${machine.ipv6Prefix}/services/${service}/";
    prefix = true;
    access = kind;
  };
  byUser = machines: f: lib.listToAttrs (map (machine: lib.nameValuePair machine.user (f machine)) machines);
in
  assert lib.assertMsg (lib.allUnique users) "Each mesh machine needs its own etcd user.";
  assert lib.assertMsg (lib.all (ms: lib.all (m: ((m.registration or null) == null) == (((lib.head ms).registration or null) == null)) ms) groups) "Configure registrationEpoch on all machines in the same mesh.";
  assert lib.assertMsg (lib.allUnique ids) "Each mesh machine needs its own authorization identity."; {
    roles = byUser access (machine:
      {meshRegistration = machine.registration or null;}
      // (
        if machine ? signed
        then let
          inherit (machine.signed) grant;
        in {
          meshAccess = {
            inherit (grant) cluster ipv6Prefix machine user;
            inherit (machine.signed) authority;
          };
          permissions = [
            {
              target = "/idr/mesh/${grant.ipv6Prefix}/access/${grant.machine}/request";
              access = "readwrite";
            }
          ];
        }
        else {
          permissions = map (permission machine "readwrite") machine.write ++ map (permission machine "read") machine.read;
        }
      ));
    # A machine that passes a runtime secret leaves the password to the RBAC
    # host, which cannot read it from the machine's configuration.
    users = byUser access (machine:
      {roles = [machine.user];}
      // lib.optionalAttrs (machine.password != null) {inherit (machine) password;}
      // lib.optionalAttrs (machine.overlap or null != null) {inherit (machine) overlap;});
  }
