# Track managed roles and memberships in the postgres database so that
# adoption preserves comments and unrelated grants. Role changes and this
# record commit together. CREATE DATABASE runs outside the transaction.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.postgresql;
  shared = import ./shared.nix {inherit top lib config systemdPackage;};
  inherit (shared) pkgs instance identifier literal exporterRole;
  clauseValue = types.oneOf [types.bool types.int types.str];
  passwordVariable = name: "IDR_PASSWORD_${builtins.substring 0 16 (builtins.hashString "sha256" name)}";
  withPassword = lib.filterAttrs (_: role: role.password != null) cfg.roles;

  # Every attribute that ALTER ROLE sets, over SQL's defaults, so that one
  # that is no longer declared returns to its default.
  roleClauses = name: role: let
    defaults = {
      SUPERUSER = false;
      CREATEDB = false;
      CREATEROLE = false;
      INHERIT = true;
      LOGIN = cfg.clients ? ${name} || role.password != null;
      REPLICATION = false;
      BYPASSRLS = false;
      "CONNECTION LIMIT" = -1;
      "VALID UNTIL" = "infinity";
    };
    declared = lib.mapAttrs' (key: lib.nameValuePair (lib.toUpper key)) role.options;
  in
    lib.concatStringsSep " " (lib.mapAttrsToList (shared.clause (key: value:
      if value
      then key
      else "NO${key}")) (defaults // declared));
  # xmin changes on ALTER ROLE. Compare it with the last applied row
  # before rewriting attributes or generating another password verifier.
  alterRole = name: role: let
    clauses = roleClauses name role;
  in ''
    SELECT NOT EXISTS (
      SELECT FROM idr_postgresql.roles AS m
      JOIN pg_authid AS r ON r.oid = m.role_id
      WHERE r.rolname = ${literal name} AND r.xmin = m.revision
        AND m.clauses = ${literal clauses}
        AND m.has_password = ${lib.boolToString (role.password != null)}
        ${lib.optionalString (role.password != null) "AND NOT :passwords_changed"}
    ) AS changed \gset
    \if :changed
      ${
      if role.password == null
      then "ALTER ROLE ${identifier name} WITH ${clauses} PASSWORD NULL;"
      else ''
        \getenv password ${passwordVariable name}
        ALTER ROLE ${identifier name} WITH ${clauses} PASSWORD :'password';
      ''
    }
      INSERT INTO idr_postgresql.roles (role_id, revision, clauses, has_password)
      SELECT oid, xmin, ${literal clauses}, ${lib.boolToString (role.password != null)}
      FROM pg_authid WHERE rolname = ${literal name}
      ON CONFLICT (role_id) DO UPDATE SET revision = excluded.revision,
        clauses = excluded.clauses, has_password = excluded.has_password;
    \endif
  '';

  # The roles that hold a database's access, which its `access` grants by
  # membership: a membership that is no longer declared is revoked, while
  # the privileges of these roles stay as they are.
  withAccess = lib.filterAttrs (_: database: database.access != {}) cfg.databases;
  accessRole = database: level: "${database}:${level}";
  accessRoles = lib.listToAttrs (lib.concatMap (name:
    map (level:
      lib.nameValuePair (accessRole name level) {
        password = null;
        options = {};
        memberOf = [];
      }) ["read" "write"])
  (lib.attrNames withAccess));
  roles =
    cfg.roles
    // accessRoles
    // lib.optionalAttrs cfg.exporter.enable {
      ${exporterRole} = {
        password = null;
        options.LOGIN = true;
        memberOf = ["pg_monitor"];
      };
    };
  accessSql = name: database: let
    read = accessRole name "read";
    write = accessRole name "write";
    forOwner = "ALTER DEFAULT PRIVILEGES FOR ROLE ${identifier database.owner}";
  in ''
    GRANT CONNECT ON DATABASE ${identifier name} TO ${identifier read}, ${identifier write};
    -- Only what is missing: a grant rewrites the object's catalog row, which
    -- a migration may change at the same time.
    SELECT format('GRANT USAGE ON SCHEMA %I TO %I', n.nspname, r.role)
    FROM pg_namespace AS n, (VALUES (${literal read}), (${literal write})) AS r (role)
    WHERE n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\_%'
      AND NOT has_schema_privilege(r.role, n.oid, 'USAGE')
    \gexec
    SELECT format('GRANT %s ON %s TO %I', g.privilege, c.oid::regclass, g.role)
    FROM pg_class AS c
    JOIN pg_namespace AS n ON n.oid = c.relnamespace
    CROSS JOIN (VALUES (${literal read}, 'SELECT'), (${literal write}, 'SELECT'), (${literal write}, 'INSERT'), (${literal write}, 'UPDATE'), (${literal write}, 'DELETE')) AS g (role, privilege)
    WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
      AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\_%'
      AND NOT has_table_privilege(g.role, c.oid, g.privilege)
    \gexec
    SELECT format('GRANT %s ON SEQUENCE %s TO %I', g.privilege, c.oid::regclass, g.role)
    FROM pg_class AS c
    JOIN pg_namespace AS n ON n.oid = c.relnamespace
    CROSS JOIN (VALUES (${literal read}, 'SELECT'), (${literal write}, 'SELECT'), (${literal write}, 'USAGE')) AS g (role, privilege)
    WHERE c.relkind = 'S'
      AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\_%'
      AND NOT has_sequence_privilege(g.role, c.oid, g.privilege)
    \gexec
    ${forOwner} GRANT USAGE ON SCHEMAS TO ${identifier read}, ${identifier write};
    ${forOwner} GRANT SELECT ON TABLES TO ${identifier read};
    ${forOwner} GRANT SELECT ON SEQUENCES TO ${identifier read};
    ${forOwner} GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ${identifier write};
    ${forOwner} GRANT USAGE, SELECT ON SEQUENCES TO ${identifier write};
  '';

  declared = {
    roles = map (name: {inherit name;}) (lib.attrNames roles);
    memberships =
      lib.concatLists (lib.mapAttrsToList (member: role:
        map (group: {
          role = group;
          inherit member;
        })
        role.memberOf)
      roles)
      ++ lib.concatLists (lib.mapAttrsToList (name: database:
        lib.mapAttrsToList (member: level: {
          role = accessRole name level;
          inherit member;
        })
        database.access)
      withAccess);
    databases =
      lib.mapAttrsToList (name: database: {
        inherit name;
        inherit (database) owner;
        options = lib.concatMapStrings (clause: " ${clause}") (lib.mapAttrsToList (shared.clause (key: value: "${key} ${lib.boolToString value}")) database.options);
      })
      cfg.databases;
  };
  set = "jsonb_to_recordset(current_setting('idr.declared')::jsonb ->";
  script = pkgs.writeText "${instance}-objects.sql" (''
      \set ON_ERROR_STOP on
      -- Statements with passwords stay out of the server's log, as Patroni
      -- keeps those that set its own roles.
      DO $$
      DECLARE
        setting record;
      BEGIN
        FOR setting IN
          SELECT s.name, s.value
          FROM (VALUES ('log_statement', 'none'), ('log_min_duration_statement', '-1'), ('log_min_error_statement', 'log'), ('pg_stat_statements.track_utility', 'off'), ('pgaudit.log', 'none')) AS s (name, value)
          JOIN pg_settings USING (name)
        LOOP
          PERFORM set_config(setting.name, setting.value, false);
        END LOOP;
      END
      $$;
      SELECT set_config('idr.declared', ${literal (builtins.toJSON declared)}, false) \g /dev/null

      BEGIN;
      CREATE SCHEMA IF NOT EXISTS idr_postgresql;
      CREATE TABLE IF NOT EXISTS idr_postgresql.roles (
        role_id oid PRIMARY KEY, revision xid, clauses text, has_password boolean,
        memberships text[] NOT NULL DEFAULT '{}'
      );
      SELECT format('CREATE ROLE %I', r.name)
      FROM ${set} 'roles') AS r (name text)
      WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r.name)
      \gexec
    ''
    + lib.concatStrings (lib.mapAttrsToList alterRole roles)
    + lib.optionalString cfg.exporter.enable ''
      -- Check the direct grant. A database's SQL may revoke PUBLIC's
      -- CONNECT after this transaction.
      SELECT format('GRANT CONNECT ON DATABASE postgres TO %I', ${literal exporterRole})
      WHERE NOT EXISTS (
        SELECT FROM pg_database AS d, aclexplode(d.datacl) AS a
        WHERE d.datname = 'postgres' AND a.grantee = ${literal exporterRole}::regrole
          AND a.privilege_type = 'CONNECT'
      )
      \gexec
    ''
    + ''
      SELECT format('GRANT %I TO %I', m.role, m.member)
      FROM ${set} 'memberships') AS m (role text, member text)
      WHERE NOT EXISTS (
        SELECT FROM pg_auth_members AS a
        WHERE a.roleid = to_regrole(quote_ident(m.role))
          AND a.member = to_regrole(quote_ident(m.member))
          AND a.grantor = 'postgres'::regrole
      )
      \gexec
      -- Not those with the admin option, which a role with CREATEROLE gets
      -- in the roles that it creates.
      SELECT format('REVOKE %I FROM %I', g.rolname, m.rolname)
      FROM pg_auth_members AS a
      JOIN pg_roles AS g ON g.oid = a.roleid
      JOIN pg_roles AS m ON m.oid = a.member
      WHERE a.grantor = 'postgres'::regrole
        AND NOT a.admin_option
        AND EXISTS (
          SELECT FROM idr_postgresql.roles AS t
          WHERE t.role_id = m.oid AND g.rolname::text = ANY(t.memberships)
        )
        AND NOT EXISTS (
          SELECT FROM ${set} 'memberships') AS d (role text, member text)
          WHERE d.role = g.rolname AND d.member = m.rolname
        )
      \gexec
      SELECT format('ALTER ROLE %I NOLOGIN PASSWORD NULL', r.rolname),
        CASE WHEN r.rolname = ${literal exporterRole} AND 'pg_monitor' = ANY(t.memberships)
          THEN format('REVOKE CONNECT ON DATABASE postgres FROM %I', r.rolname)
        END
      FROM pg_roles AS r JOIN idr_postgresql.roles AS t ON t.role_id = r.oid
      WHERE r.rolname NOT IN (SELECT name FROM ${set} 'roles') AS d (name text))
      \gexec
      DELETE FROM idr_postgresql.roles WHERE role_id NOT IN (
        SELECT to_regrole(quote_ident(name)) FROM ${set} 'roles') AS d (name text)
      );
      WITH grants AS (
        SELECT r.oid, ARRAY(
          SELECT role FROM ${set} 'memberships') AS d (role text, member text)
          WHERE d.member = r.rolname ORDER BY role
        ) AS memberships FROM pg_roles AS r
      )
      UPDATE idr_postgresql.roles AS t SET memberships = g.memberships
      FROM grants AS g WHERE t.role_id = g.oid AND t.memberships <> g.memberships;
      COMMIT;

      SELECT format('CREATE DATABASE %I OWNER %I', d.name, d.owner) || d.options
      FROM ${set} 'databases') AS d (name text, owner text, options text)
      WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = d.name)
      \gexec
      SELECT format('ALTER DATABASE %I OWNER TO %I', d.name, d.owner)
      FROM ${set} 'databases') AS d (name text, owner text)
      JOIN pg_database AS p ON p.datname = d.name
      WHERE pg_get_userbyid(p.datdba) <> d.owner
      \gexec
    '');
in {
  imports = [
    (top.idr-lib.blockSecretRotation "PostgreSQL on ${config.systemd.unitName} accepts one password per role. Give clients a second role before changing their login."
      (lib.mapAttrsToList (_: role: role.password) withPassword))
  ];
  options.idr.postgresql = {
    roles = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          password = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = ''
              The role's password, for a login that a `pg_hba` line lets
              authenticate by password; null removes it. A role has one
              password: to rotate it without downtime, move the application
              to a new role.
            '';
          };
          memberOf = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["pg_read_all_data"];
            description = "Roles that this role is a member of. Removing a declared membership revokes it. Unrelated memberships are preserved.";
          };
          options = mkOption {
            type = types.attrsOf clauseValue;
            default = {};
            example = {
              "CONNECTION LIMIT" = 50;
              CREATEROLE = true;
            };
            description = ''
              Clauses of `ALTER ROLE … WITH`, over SQL's defaults: `true` gives
              `KEY`, `false` gives `NOKEY`, a number or text `KEY value`. They
              are all applied each time, so a clause that is no longer
              declared returns to its default. `LOGIN` is true by default for
              clients and roles with a password.
            '';
          };
        };
      });
      default = {};
      description = "Roles that the module creates and keeps as declared, besides those of `clients`. A role that is no longer declared loses its login and password.";
    };

    databases = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          owner = mkOption {
            type = types.str;
            default = name;
            defaultText = lib.literalMD "the database's name";
            description = "The role that owns the database: one of `roles` or `clients`, or `postgres`.";
          };
          extensions = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["vector"];
            description = "Extensions that the superuser creates in the database, from `package`. They stay when no longer declared.";
          };
          options = mkOption {
            type = types.attrsOf clauseValue;
            default = {};
            example = {
              LOCALE_PROVIDER = "icu";
              ICU_LOCALE = "de-DE";
              TEMPLATE = "template0";
            };
            description = "Clauses of `CREATE DATABASE`, used only when the database is created: a number or text gives `KEY value`, a boolean `KEY true` or `KEY false`.";
          };
          access = mkOption {
            type = types.attrsOf (types.enum ["read" "write"]);
            default = {};
            example = {
              analysts = "read";
              support = "write";
            };
            description = ''
              Roles of `roles` or `clients` that read, or also write, every
              table and sequence of the database, including those that its
              owner creates later. A role gets this access as a member of
              `<database>:read` or `<database>:write`, which the module
              creates; a role that is no longer listed loses it.
            '';
          };
          sql = mkOption {
            type = types.lines;
            default = "";
            example = "GRANT SELECT (id, status) ON orders TO support;";
            description = "SQL that the superuser runs in the database each time the roles and databases are applied, after they exist and after its `extensions` and `access`. It must succeed again on its own result.";
          };
        };
      }));
      default = {};
      description = "Databases that the module creates, besides those of `clients`. They stay when no longer declared.";
    };
  };

  config = {
    assertions =
      lib.mapAttrsToList (name: _: {
        assertion = !(cfg.roles ? ${name}) && builtins.stringLength name <= 63;
        message = "The generated PostgreSQL access role ${name} must fit in 63 bytes and cannot also be a role or client.";
      })
      accessRoles
      ++ lib.mapAttrsToList (name: database: {
        assertion = database.owner == "postgres" || cfg.roles ? ${database.owner};
        message = "idr.postgresql.databases.${name}.owner of service ${config.systemd.unitName} is ${database.owner}, which is neither in roles or clients nor postgres.";
      })
      cfg.databases
      ++ lib.concatLists (lib.mapAttrsToList (name: database:
        lib.mapAttrsToList (member: _: {
          assertion = cfg.roles ? ${member};
          message = "idr.postgresql.databases.${name}.access of service ${config.systemd.unitName} names ${member}, which is neither in roles nor in clients.";
        })
        database.access)
      cfg.databases);
    idr.secrets-used = lib.mapAttrsToList (_: role: role.password) withPassword;
    idr.postgresql.internal.objects = {
      script = "${script}";
      passwords = lib.mapAttrs' (name: role: lib.nameValuePair (passwordVariable name) role.password.path) withPassword;
      databases = lib.filterAttrs (_: sql: sql != "") (lib.mapAttrs (name: database:
        lib.concatMapStrings (extension: "CREATE EXTENSION IF NOT EXISTS ${identifier extension};\n") database.extensions
        + lib.optionalString (database.access != {}) (accessSql name database)
        + database.sql)
      cfg.databases);
    };
    systemd.services.apply.serviceConfig.SupplementaryGroups = lib.unique (lib.mapAttrsToList (_: role: role.password.group) withPassword);
  };
}
