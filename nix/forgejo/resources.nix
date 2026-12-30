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
  actions = opt (types.submodule {
    options = {
      secrets = opt (types.attrsOf top.idr-lib.types.secret) {} "Runtime secrets for Actions workflows, by name. Removing a managed name deletes the secret.";
      variables = opt (types.attrsOf types.nonEmptyStr) {} "Plain text Actions variables by name. Removing a managed name deletes the variable.";
    };
  }) {} "Secrets and variables for workflows. A repository entry overrides an organization entry of the same kind and name.";
  branchProtections = opt (types.attrsOf (types.nullOr (types.attrsOf (types.oneOf [types.bool types.str types.ints.unsigned (types.listOf types.str)])))) {} ''
    Branch protection REST fields by exact branch name or glob. The key supplies
    rule_name. Only declared fields are managed. Set a rule to null to delete
    it explicitly. Omitted rules remain in Forgejo.
  '';
  repositories = opt (types.attrsOf (types.submodule {options = resource // {inherit actions branchProtections;};})) {} "Repositories by name under this owner.";
  hasActions = scope: scope.actions.secrets != {} || scope.actions.variables != {};
  organizations = lib.attrValues cfg.organizations;
  owners = organizations ++ lib.attrValues cfg.users;
  repos = lib.concatMap (owner: lib.attrValues owner.repositories) owners;
  hasProtections = lib.any (repo: repo.branchProtections != {}) repos;
  scopes = lib.filter hasActions (organizations ++ repos);
  validNames = variables: attrs: let
    keys = map lib.toUpper (lib.attrNames attrs);
  in
    lib.allUnique keys
    && !(variables && lib.elem "CI" keys)
    && lib.all (key: builtins.match "[A-Z_][A-Z0-9_]*" key != null && builtins.match "(FORGEJO|GITEA|GITHUB)_.*" key == null) keys;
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
  # Forgejo updates only flags it receives. Send the defaults explicitly
  # so a removed login rule cannot keep granting access.
  accessDefaults = type:
    if type == "oauth"
    then {
      admin-group = "";
      restricted-group = "";
      required-claim-name = "";
      required-claim-value = "";
      attribute-ssh-public-key = "";
      skip-local-2fa = false;
      allow-username-change = false;
      group-claim-name = "";
      group-team-map = "";
      group-team-map-removal = false;
      dyn-group-maps = "";
      dyn-group-maps-removal = false;
      quota-group-claim-name = "";
      quota-group-map = "";
      quota-group-map-removal = false;
    }
    else {
      admin-filter = "";
      restricted-filter = "";
      public-ssh-key-attribute = "";
      skip-local-2fa = false;
      skip-tls-verify = false;
      allow-deactivate-all = false;
    };
  sources =
    lib.mapAttrs (name: s: let
      # An empty list repeats its flag zero times, so the default applies.
      given = lib.filterAttrs (_: value: value != []) s.settings;
      settings =
        accessDefaults s.type
        // lib.optionalAttrs (s.type == "ldap") {synchronize-users = false;}
        // lib.optionalAttrs (lib.elem name providers) {scopes = "openid";}
        // given
        // lib.optionalAttrs (name == provider) {
          group-team-map = builtins.toJSON grouped;
          # Login-time removal cannot distinguish an individual grant from
          # a group grant. Deployment reconciles both against the roster.
          group-team-map-removal = given.group-team-map-removal or (!mixed);
          group-claim-name = given.group-claim-name or "groups";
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
  profile = r:
    {inherit (r) settings create;}
    // lib.optionalAttrs (r.branchProtections or {} != {}) {inherit (r) branchProtections;}
    // lib.optionalAttrs (r ? actions && hasActions r) {
      actions = {
        secrets = lib.mapAttrs' (k: s: lib.nameValuePair (lib.toUpper k) (credential s)) r.actions.secrets;
        variables = lib.mapAttrs' (k: v: lib.nameValuePair (lib.toUpper k) v) r.actions.variables;
      };
    };
  # Write is the highest level that Forgejo knows for a single unit, but it
  # takes a map with no level except admin for the administration of whole
  # repositories. An empty map would keep the levels that the team has.
  unitLevels = fields:
    fields
    // lib.optionalAttrs (fields ? units_map) {
      units_map =
        if fields.units_map == {}
        then {"repo.ext_wiki" = "none";}
        else
          lib.mapAttrs (_: level:
            if level == "admin"
            then "write"
            else level)
          fields.units_map;
    };
  validUser = n: u:
    lib.toLower n
    != "idr-admin"
    && lib.count (v: v != null) [u.password u.subject u.existingId] == 1
    && (u.subject == null || provider != null)
    && (u.create ? email || u.settings ? email)
    && lib.all (attrs: lib.intersectLists ["password" "source_id" "login_name" "username"] (lib.attrNames attrs) == []) [u.create u.settings];
in {
  inherit hasProtections;
  actionSecrets = lib.concatMap (scope: lib.attrValues scope.actions.secrets) scopes;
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
          inherit repositories actions;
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
      assertion = lib.all (repo:
        lib.all (name: let
          rule = repo.branchProtections.${name};
        in
          !lib.elem name ["" "." ".."]
          && (rule == null || !(rule ? branch_name || rule ? rule_name))) (lib.attrNames repo.branchProtections))
      repos;
      message = "Use each Forgejo branch protection's name or pattern as its attribute name. Omit branch_name and rule_name.";
    }
    {
      assertion = lib.all (scope: validNames false scope.actions.secrets && validNames true scope.actions.variables) scopes;
      message = "Give Forgejo Actions secrets and variables distinct case-insensitive names within each kind and scope. Use letters, digits and underscores without a leading digit or the prefixes FORGEJO_, GITEA_ and GITHUB_. CI cannot be a variable name.";
    }
    {
      assertion =
        (scopes == [] && !hasProtections)
        || (lib.allUnique (map lib.toLower (lib.attrNames cfg.organizations ++ lib.attrNames cfg.users))
          && lib.all (o: lib.allUnique (map lib.toLower (lib.attrNames o.repositories))) owners);
      message = "Declare each Forgejo owner and repository under one spelling of its case-insensitive name when managing Actions or branch protections.";
    }
    {
      assertion = scopes == [] || (!lib.elem (cfg.settings.actions.ENABLED or true) [false "false"] && lib.all (r: !hasActions r || (r.settings.has_actions or true) != false) repos);
      message = "Enable Actions in Forgejo and in each repository with Actions secrets or variables.";
    }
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
        inherit (u) subject existingId;
        repositories = lib.mapAttrs (_: profile) u.repositories;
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
        repositories = lib.mapAttrs (_: profile) o.repositories;
        teams = lib.mapAttrs (_: t: {
          profile = {
            create = unitLevels t.create;
            settings = unitLevels (
              # Forgejo ignores units_map on an admin team without a non-admin
              # permission. It derives the actual level from the map.
              lib.optionalAttrs (t.settings ? units_map) {permission = "read";}
              // lib.optionalAttrs (!(t.create.includes_all_repositories or false)) {includes_all_repositories = false;}
              // t.settings
            );
          };
          members = resolve t.members;
          inherit (t) repositories;
        }) (teams o);
      })
      cfg.organizations;
  };
}
