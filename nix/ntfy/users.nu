# ntfy deletes omitted config users along with their preferences and tokens.
# Read the CLI's non-provisioning view before starting the server. Its last
# row is the anonymous account, even with no real users.
def check-users [binary: path, config: path, settings: record] {
  if ($settings.database-url? | is-empty) and (($settings.auth-file? | is-empty) or not ($settings.auth-file | path exists)) {
    return
  }
  let listing = ^$binary user --config $config list | complete
  if $listing.exit_code != 0 {
    error make {msg: "Could not read ntfy accounts before provisioning"}
  }
  let rows = $listing.stdout | lines | where {str starts-with 'user '}
  let users = $rows | parse --regex '^user (?<name>[-_.+@a-zA-Z0-9]+|\*) \(role: (?:user|admin|anonymous), tier: [^,]+(?<managed>, server config)?\)$'
  if ($users | length) != ($rows | length) or ($users | is-empty) or ($users | last).name != '*' {
    error make {msg: "Incomplete ntfy account listing"}
  }
  let names = $settings.auth-users? | default [] | each {|line| $line | split row ':' | first | str trim }
  for user in $users {
    if ($user.managed | is-not-empty) and $user.name not-in $names {
      error make {msg: $"ntfy would delete the omitted account ($user.name). Keep it declared and revoke its access instead."}
    }
  }
}
