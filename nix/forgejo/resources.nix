{
  top,
  lib,
  pkgs,
  cfg,
  credential,
  base,
}: let
  inherit (lib) types mkOption;
  opt = type: default: description: mkOption {inherit type default description;};
  names = opt (types.listOf types.str) [];
  resource = {
    create = opt (types.attrsOf (pkgs.formats.json {}).type) {} "Forgejo REST fields sent only on creation.";
    settings = opt (types.attrsOf (pkgs.formats.json {}).type) {} "Forgejo REST fields managed on every deployment.";
  };
  repositories = opt (types.attrsOf (types.submodule {options = resource;})) {} "Repositories by name under this owner.";
  members = description:
    opt (types.submodule {
      options = {
        groups = names "Groups from team.toml, also mapped at OIDC login.";
        users = names "Additional Forgejo login names.";
      };
    }) {}
    description;
  providers = lib.attrNames (lib.filterAttrs (_: s: s.type == "oauth" && s.settings.provider or null == "openidConnect") cfg.authSources);
  provider =
    if cfg.oidcSource != null
    then cfg.oidcSource
    else if lib.length providers == 1
    then lib.head providers
    else null;
  team = lib.filterAttrs (_: m: !(m.system or false)) top.idr-lib.team;
  login = n: m: m.uid or n;
  population = lib.mapAttrs' (n: m: lib.nameValuePair (login n m) m.mail) team;
  resolve = m: lib.unique (m.users ++ lib.mapAttrsToList login (lib.filterAttrs (_: u: lib.intersectLists m.groups (u.groups or []) != []) team));
  teams = o:
    o.teams
    // {
      Owners = {
        members = o.owners;
        settings = {};
        create = {};
        repositories = [];
      };
    };
  mappings = lib.concatLists (lib.mapAttrsToList (org: o: lib.concatLists (lib.mapAttrsToList (name: t: map (group: {inherit org name group;}) t.members.groups) (teams o))) cfg.organizations);
  mixed = lib.any (o: lib.any (t: t.members.groups != [] && t.members.users != []) (lib.attrValues (teams o))) (lib.attrValues cfg.organizations);
  grouped = lib.mapAttrs (_: rows: lib.mapAttrs (_: entries: map (r: r.name) entries) (lib.groupBy (r: r.org) rows)) (lib.groupBy (r: r.group) mappings);
  sources =
    lib.mapAttrs (name: s: let
      settings =
        # update-oauth keeps omitted flags, including a former provider's
        # group mappings. Explicit mappings on other sources take precedence.
        lib.optionalAttrs (lib.elem name providers) {group-team-map = "{}";}
        // s.settings
        // lib.optionalAttrs (name == provider) {
          group-team-map = builtins.toJSON grouped;
          # Login-time removal cannot distinguish an individual grant from
          # a group grant. Deployment reconciles both against the roster.
          group-team-map-removal = s.settings.group-team-map-removal or (!mixed);
          group-claim-name = s.settings.group-claim-name or "groups";
        };
      flag = key: value:
        "--${key}="
        + (
          if lib.isBool value
          then lib.boolToString value
          else toString value
        );
    in {
      kind = s.type;
      flags = lib.concatLists (lib.mapAttrsToList (key: v: map (flag key) (lib.toList v)) (lib.filterAttrs (_: v: !top.idr-lib.isSecret v) settings));
      files = lib.mapAttrs' (key: v: lib.nameValuePair "IDR_${lib.toUpper (lib.replaceStrings ["-"] ["_"] key)}_FILE" (credential v)) (lib.filterAttrs (_: top.idr-lib.isSecret) settings);
    })
    cfg.authSources;
  profile = r: {inherit (r) settings create;};
  validUser = n: u:
    lib.toLower n
    != "idr-admin"
    && lib.count (v: v != null) [u.password u.subject u.existingId] == 1
    && (u.subject == null || provider != null)
    && (u.create ? email || u.settings ? email)
    && lib.all (attrs: lib.intersectLists ["password" "source_id" "login_name" "username"] (lib.attrNames attrs) == []) [u.create u.settings];
in {
  options = {
    oidcSource = opt (types.nullOr types.str) null "OIDC source for team membership and subjects. Defaults to the sole OpenID Connect source.";
    authSources = opt (types.attrsOf (types.submodule {
      options = {
        type = mkOption {
          type = types.enum ["oauth" "ldap" "ldap-simple"];
          description = "Forgejo admin auth command suffix.";
        };
        settings = opt (types.attrsOf (types.oneOf [top.idr-lib.types.settingsSecret types.str types.int types.bool (types.listOf types.str)])) {} "CLI flags without leading dashes. Lists repeat a flag. Supply secret and bind-password as secrets.";
      };
    })) {} "Forgejo authentication sources by name.";
    users = opt (types.attrsOf (types.submodule {
      options =
        resource
        // {
          inherit repositories;
          password = opt (types.nullOr top.idr-lib.types.secret) null "Initial local password, only used on creation.";
          existingId = opt (types.nullOr types.ints.positive) null "Numeric Forgejo ID of an existing local account to adopt. The account must already exist.";
          subject = opt (types.nullOr types.nonEmptyStr) null "Immutable OIDC subject for pre-provisioning instead of a local account.";
        };
    })) {} "Local accounts and pre-provisioned OIDC accounts by login.";
    organizations = opt (types.attrsOf (types.submodule {
      options =
        resource
        // {
          inherit repositories;
          owners = members "Members of the Owners team.";
          teams = opt (types.attrsOf (types.submodule {
            options =
              resource
              // {
                members = members "Authoritative membership of this team.";
                repositories = names "Repository names in this organization granted to the team.";
              };
          })) {} "Teams by name, apart from Owners.";
        };
    })) {} "Organizations by name.";
  };
  assertions = [
    {
      assertion = lib.all (s: !(s.settings ? id || s.settings ? name)) (lib.attrValues cfg.authSources);
      message = "Forgejo identifies authentication sources by their attribute names. Leave id and name out of CLI settings.";
    }
    {
      assertion = lib.all (o: lib.all (t: t.settings ? units_map || t.settings ? units || t.settings.permission or null == "admin" || t.create ? units_map || t.create ? units || t.create.permission or null == "admin") (lib.attrValues o.teams)) (lib.attrValues cfg.organizations);
      message = "Give new Forgejo teams unit permissions or admin permission.";
    }
    {
      assertion = (provider == null && mappings == [] && cfg.oidcSource == null && (providers == [] || team == {})) || lib.elem provider providers;
      message = "Select idr.forgejo.oidcSource for team accounts and group mappings when there is no unique OIDC provider.";
    }
    {
      assertion = lib.all (n: validUser n cfg.users.${n}) (lib.attrNames cfg.users);
      message = "Forgejo users require an email and exactly one of password, existingId or an OIDC subject with a provider. Reserve idr-admin and give credentials outside REST settings.";
    }
    {
      assertion = lib.all (o: !(o.teams ? Owners)) (lib.attrValues cfg.organizations);
      message = "Use owners for Forgejo's Owners team.";
    }
    {
      assertion = lib.all (s: lib.all (key: top.idr-lib.isSecret s.settings.${key} == lib.elem key ["secret" "bind-password"]) (lib.attrNames s.settings)) (lib.attrValues cfg.authSources);
      message = "Forgejo CLI secrets belong in secret or bind-password and must be runtime references.";
    }
  ];
  plan = {
    inherit base provider sources;
    population =
      if provider == null
      then {}
      else population;
    users =
      lib.mapAttrs (_: u: {
        inherit (u) repositories subject existingId;
        profile = profile u;
        password =
          if u.password == null
          then null
          else credential u.password;
      })
      cfg.users;
    organizations =
      lib.mapAttrs (_: o: {
        profile = profile o;
        inherit (o) repositories;
        teams = lib.mapAttrs (_: t: {
          profile = profile t;
          members = resolve t.members;
          inherit (t) repositories;
        }) (teams o);
      })
      cfg.organizations;
  };
}
