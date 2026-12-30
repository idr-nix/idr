def main [server: path, runtime: path, --pgbench: path] {
  let json = $runtime | path join settings.json
  let file = $runtime | path join config.cfg
  let settings = open --raw $json | from json
  $settings | to toml | save --force $file
  rm $json
  if $env.CREDENTIALS_DIRECTORY? != null {
    let password = $env.CREDENTIALS_DIRECTORY | path join password
    if ($password | path exists) {
      $env.PGPASSWORD = open --raw $password | decode utf-8 | str trim --right --char "\n"
    }
  }
  # acme-dns keeps serving if table creation fails at startup. Unlike
  # psql, pgbench parses a full DSN in PGDATABASE, keeping it out of argv.
  if $pgbench != null {
    with-env {PGCONNECT_TIMEOUT: "5", PGDATABASE: $settings.database.connection} {
      if ('SELECT 1;' | ^$pgbench --no-vacuum --transactions=1 --file=- | complete).exit_code != 0 {
        error make {msg: "Cannot connect to the acme-dns PostgreSQL database. Check reachability, credentials and libpq connection options."}
      }
    }
  }
  exec $server -c $file
}
