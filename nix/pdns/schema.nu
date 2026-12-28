# Both shipped schemas have the same tables. Check them together so a
# partial restore fails before the server starts answering queries.
const check = '
SELECT domains.catalog, records.ordername, cryptokeys.published
FROM domains, records, supermasters, comments, domainmetadata, cryptokeys, tsigkeys
WHERE false;
'

def main [config: path, schema: path] {
  let db = open --raw $config
    | parse --regex '(?m)^(?<key>launch|gsqlite3-database|gpgsql-[a-z-]+)=(?<value>.*)$'
    | reduce --fold {} {|field out| $out | insert $field.key $field.value }

  if $db.launch == "gsqlite3" {
    let file = $db.gsqlite3-database
    let empty = ^sqlite3 -bail $file "SELECT NOT EXISTS (SELECT 1 FROM sqlite_schema);"
    if $empty == "1" {
      $"BEGIN IMMEDIATE;\n(open --raw $schema)\n($check)\nCOMMIT;" | ^sqlite3 -bail $file
    } else {
      ^sqlite3 -bail $file $check
    }
    return
  }

  # Each replica can start first. The catalog read needs a new snapshot
  # after taking the lock so it sees the first server's committed schema.
  let setup = r#'
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT pg_advisory_xact_lock(hashtextextended('pdns-schema', 0));
SELECT NOT EXISTS (
  SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = ANY (current_schemas(false))
) AS empty \gset
\if :empty
\i :schema
\endif
'#
  let extra = $db.gpgsql-extra-connection-parameters? | default ""
  let connection = {
    PGHOST: $db.gpgsql-host?
    PGPORT: $db.gpgsql-port?
    PGDATABASE: $db.gpgsql-dbname?
    PGUSER: $db.gpgsql-user?
    PGPASSWORD: $db.gpgsql-password?
    PGCONNECT_TIMEOUT: "5"
  } | compact --empty
  with-env $connection {
    $"($setup)($check)\nCOMMIT;" | ^psql -Xwq -v ON_ERROR_STOP=1 -v $"schema=($schema)" --dbname $extra out> /dev/null
  }
}
