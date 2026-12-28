# libpq reads a password from its environment, but not from a file that
# holds the password alone.
def main [server: path] {
  $env.PGPASSWORD = open --raw ($env.CREDENTIALS_DIRECTORY | path join PGPASSWORD) | decode utf-8 | str replace --regex '\r?\n$' ''
  exec $server
}
