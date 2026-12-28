# The same local PostgreSQL settings and initdb options as a mesh member,
# without Patroni. Keep files containing secrets outside the data directory.
def main [file: path, configuration: path, --reload] {
  let member = open $file
  let runtime = $member.environment.PGHOST
  let settings = open --raw $configuration | from json | get postgresql
  let parameters = $settings.parameters | items {|key, value|
    let text = if ($value | describe | str starts-with "list") { $value | str join "," } else { $value | into string }
    let escaped = $text | str replace --all '\' '\\' | str replace --all "'" "''" | str replace --all "\n" '\n' | str replace --all "\r" '\r'
    $"($key) = '($escaped)'"
  }
  for entry in [
    {file: postgresql.conf, lines: $parameters}
    {file: pg_hba.conf, lines: $settings.pg_hba}
    {file: pg_ident.conf, lines: $settings.pg_ident}
  ] {
    let path = $runtime | path join $entry.file
    $entry.lines | str join "\n" | $in + "\n" | save --force $"($path).new"
    mv --force $"($path).new" $path
  }
  if not $reload and not ($member.pgdata | path exists) {
    ^initdb -D $member.pgdata -U postgres ...$member.initdb
  }
}
