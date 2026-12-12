# Has an application load its configuration again, and fails when it refuses
# the configuration: a signal could not fail the deployment that brought it.
# curl makes the request: Nushell's client does not reach an IPv6 literal.
def main [curl: path, application: string, url: string] {
  let result = ^$curl --silent --show-error --request POST --max-time 120 --write-out "\n%{http_code}" $url | complete
  if $result.exit_code != 0 {
    print --stderr $"($application) did not answer its reload request: ($result.stderr | str trim)"
    exit 1
  }
  let lines = $result.stdout | lines
  if ($lines | last) != "200" {
    print --stderr $"($application) refused its configuration: ($lines | drop 1 | str join (char nl))"
    exit 1
  }
}
