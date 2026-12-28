const flags = ["-q" "--noproxy" "*" "--silent" "--fail"]

def password [path: path] {
  let value = open --raw $path | decode utf-8 | str replace --regex '[\r\n]+$' ''
  if $value in ["" "admin"] { error make {msg: "Choose a non-default SonarQube administrator password."} }
  $value
}

def header [password: string] {
  $"Authorization: Basic ($'admin:($password)' | encode base64)"
}

def valid [curl: path, url: string, password: string] {
  let response = header $password | ^$curl ...$flags --max-time 30 --header @- $"($url)/api/authentication/validate" | complete
  if $response.exit_code != 0 { error make {msg: "Could not check the SonarQube administrator credential."} }
  $response.stdout | from json | get valid
}

# A standby can take over after the newer owner has already promoted
# the prepared credential. Use it until this machine catches up.
def "main provision" [curl: path, url: string, program: path, controller: path] {
  for slot in [auth next] {
    let path = $env.CREDENTIALS_DIRECTORY | path join $slot
    if (valid $curl $url (password $path)) { exec $program $controller $path }
  }
  error make {msg: "SonarQube rejected both provisioner credentials."}
}

def main [curl: path, url: string, pid: int, current: path, next?: path, previous?: path] {
  let desired = password $current
  mut migration = false
  loop {
    if not ($"/proc/($pid)" | path exists) {
      error make {msg: "SonarQube stopped during startup."}
    }
    let state = try { ^$curl ...$flags --max-time 5 $"($url)/api/system/status" | from json | get status }
    if $state == "UP" { break }
    if $state == "DB_MIGRATION_NEEDED" and not $migration {
      print --stderr $"After backing up the database and stopping other candidates, run the migration at ($url)/setup."
      $migration = true
    }
    sleep 1sec
  }

  if (valid $curl $url $desired) { return }
  if $next != null and (valid $curl $url (password $next)) { return }

  # Only the factory password or the predecessor may be replaced. Send
  # both credentials over stdin and verify even after a request timeout.
  let prior = if $previous != null { password $previous }
  let old = if $prior != null and $prior != $desired and (valid $curl $url $prior) { $prior } else { "admin" }
  let body = {login: admin, previousPassword: $old, password: $desired} | url build-query
  [$'header = "(header $old)"' $'data = "($body)"'] | str join (char nl)
    | ^$curl ...$flags --max-time 30 --config - $"($url)/api/users/change_password"
    | complete | ignore
  if not (valid $curl $url $desired) {
    error make {msg: "SonarQube rejected the administrator credential. Supply the current password, or check password policy on first startup."}
  }
}
