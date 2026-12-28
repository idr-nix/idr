# Each server can be the first to run a new release. Keep the PostgreSQL
# session open around both calls, including the check for an interrupted
# first setup. Repeating setup on a populated store risks a version reset
# if the tool cannot read the current version.
const migrate = r#'
-- The Nixpkgs psql wrapper exports this. Temporal's Go driver panics on it.
\setenv PGSYSCONFDIR
-- A blocking lock request keeps a snapshot, preventing visibility's
-- CREATE INDEX CONCURRENTLY from completing on the member with the lock.
SELECT 1 WHERE NOT pg_try_advisory_lock(hashtextextended('temporal-sql-tool', 0)) \watch i=1 m=1
SELECT to_regclass('schema_version') IS NOT NULL AS versioned \gset
\if :versioned
  SELECT EXISTS (SELECT FROM schema_version WHERE version_partition = 0) AS versioned \gset
\endif
\if :versioned
\else
  \! temporal-sql-tool setup-schema -v 0.0
  \if :SHELL_ERROR
    DO $$ BEGIN RAISE EXCEPTION 'Temporal schema setup failed'; END $$;
  \endif
\endif
\! temporal-sql-tool update-schema --schema-name postgresql/v12/"$TEMPORAL_STORE"
\if :SHELL_ERROR
  DO $$ BEGIN RAISE EXCEPTION 'Temporal schema upgrade failed'; END $$;
\endif
'#

def upgrade [sql: record, store: string] {
  let endpoint = $sql.connectAddr | parse --regex '^(?<host>.+):(?<port>\d+)$' | first
  let tls = $sql.tls? | default {}
  let attrs = (if $tls.enabled? == true {
    {
      sslmode: (if $tls.enableHostVerification? == true { "verify-full" } else { "require" })
      sslrootcert: ($tls.caFile? | default "")
      sslcert: ($tls.certFile? | default "")
      sslkey: ($tls.keyFile? | default "")
    }
  } else { {sslmode: "disable"} }) | merge ($sql.connectAttributes? | default {})
  let password = $sql.password? | default ""
  with-env {
    PGHOST: ($endpoint.host | str replace --regex '^\[(.*)\]$' '$1')
    PGPORT: $endpoint.port
    PGUSER: $sql.user
    PGPASSWORD: $password
    PGDATABASE: $sql.databaseName
    PGCONNECT_TIMEOUT: "5"
    PGSSLMODE: $attrs.sslmode
    PGSSLROOTCERT: ($attrs.sslrootcert? | default "")
    PGSSLCERT: ($attrs.sslcert? | default "")
    PGSSLKEY: ($attrs.sslkey? | default "")
    SQL_HOST: $endpoint.host
    SQL_PORT: $endpoint.port
    SQL_USER: $sql.user
    SQL_PASSWORD: $password
    SQL_DATABASE: $sql.databaseName
    SQL_PLUGIN: $sql.pluginName
    SQL_CONNECT_ATTRIBUTES: ($attrs | url build-query)
    TEMPORAL_STORE: $store
  } {
    $migrate | ^psql -Xqw -v ON_ERROR_STOP=1
  }
}

def main [config: path] {
  let stores = open --raw $config | from json | get persistence.datastores
  upgrade $stores.default.sql temporal
  upgrade $stores.visibility.sql visibility
}
