def credential [name: string] {
  open --raw ($env.CREDENTIALS_DIRECTORY | path join $name) | decode utf-8 | str replace --regex '\r?\n$' ''
}

def main [server: path, configuration: path] {
  let plan = open --raw $configuration | from json
  for name in $plan.credentials {
    let value = if ($name | str ends-with "_FILE") {
      $env.CREDENTIALS_DIRECTORY | path join $name
    } else {
      credential $name
    }
    if $value == "" { error make {msg: $"Empty GoAlert credential ($name)"} }
    load-env { $name: $value }
  }

  if $plan.admin != null {
    ^$server migrate
    # This URL contains only public connection parameters. Both clients read PGPASSWORD.
    let first = ^psql -XwqAt --dbname $env.GOALERT_DB_URL -c 'SELECT NOT EXISTS (SELECT FROM users)'
    if ($first | str trim) == "t" {
      let password = credential initial
      if ($password | str length --chars) < 8 or ($password | str length --utf-8-bytes) > 72 or $password =~ '[[:cntrl:]]' {
        error make {msg: "Use a GoAlert administrator password of at least 8 characters and at most 72 bytes, without control characters."}
      }
      # add-user accepts either a command-line password or a terminal prompt.
      $"($password)\n" | ^script --echo never --quiet --return --command $plan.admin /dev/null out> /dev/null
    }
  }
  exec $server ...$plan.args
}
