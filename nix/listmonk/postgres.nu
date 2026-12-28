# listmonk builds a lib/pq DSN by joining the values in config.toml.
# psql reads the same connection, but PG* variables take unquoted values.
def pg-value [value: string] {
  $value | str replace --regex "(?s)^'(.*)'$" '$1' | str replace --all --regex '\\(.)' '$1'
}

def --env postgres [cfg: path] {
  let db = open --raw $cfg | from toml | get db
  load-env {
    PGHOST: (pg-value $db.host)
    PGPORT: ($db.port | into string)
    PGDATABASE: (pg-value $db.database)
    PGUSER: (pg-value $db.user)
    PGPASSWORD: (pg-value ($db.password? | default ""))
    PGSSLMODE: $db.ssl_mode
    PGCONNECT_TIMEOUT: "5"
    PG_EXTRA: ($db.params? | default "")
  }
}
