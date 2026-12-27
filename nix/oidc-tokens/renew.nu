# Keeps a token in its files: gets one from the issuer, and the next when two
# thirds of its life have passed. While the issuer gives none, the files keep
# the last.
def main [settings: path] {
  let token = open $settings
  let issuer = $token.issuer | str trim --right --char "/"
  let file = $env.CREDENTIALS_DIRECTORY? | default "" | path join client-secret
  let secret = if ($file | path exists) { open --raw $file | str trim }
  let renewed = $token.directory | path join .renewed
  # Also while the issuer gives no token.
  retire $token
  # A restart, as for a changed client secret, is ready at once while the
  # files keep an unexpired token of these settings. With resume, that token
  # stays until its renewal is due. Without, the unit gets a new one at once.
  let kept = kept $token $renewed
  if $kept != null {
    tell --ready $"the files keep a token, to be renewed at ($kept.renew_at * 1_000_000_000 | into datetime | format date "%+")"
    # A workload's unit stops and starts with the workload, whose followers
    # have just read the token: it lasts them until its renewal.
    if $token.resume { pause ($kept.renew_at - (date now | into int) // 1_000_000_000) }
  }
  loop {
    let seconds = try {
      let provider = http get --max-time 20sec $"($issuer)/.well-known/openid-configuration"
      let answer = if $token.grant == "device_code" {
        by-device $token $secret $provider
      } else {
        granted (ask $token $secret $provider.token_endpoint ($token.parameters | merge {grant_type: client_credentials}))
      }
      let now = (date now | into int) // 1_000_000_000
      let expires = $now + ($answer.expires_in | into int)
      # A user's ID token may end before the access token does.
      let life = ([$expires] | append (told $answer | get --optional exp) | compact | math min) - $now
      let variables = {
        ACCESS_TOKEN: $answer.access_token
        ID_TOKEN: ($answer.id_token? | default "")
        EXPIRES_AT: ($expires | into string)
        CLIENT_ID: $token.clientId
        ISSUER: $token.issuer
      }
      for file in $token.files {
        let made = with-env $variables {
          if $file.exec != null {
            ^$file.exec | complete
          } else {
            $file.template | ^envsubst "$ACCESS_TOKEN $ID_TOKEN" | complete
          }
        }
        if $made.exit_code != 0 { error make {msg: $"($file.name) is not made: ($made.stderr | str trim)"} }
        keep ($token.directory | path join $file.name) $made.stdout
      }
      tell --ready $"a token for ($life) s"
      # Root watches this file to tell the followers of the others. Written
      # once the unit is ready, it starts root's unit after the start of a
      # follower that waited for the first token, which root leaves running.
      if $token.files != [] {
        keep $renewed ({version: 1, settings: $token, expires_at: ($now + $life), renew_at: ($now + $life * 2 // 3)} | to json --raw)
      }
      $life * 2 // 3
    } catch {|error|
      print --stderr $"no token from ($issuer): (cause $error)"
      10
    }
    pause ([$seconds 5] | math max)
  }
}

# sleep does not count the time that the machine is suspended, which its
# uptime does: a workstation that wakes renews within ten seconds.
def pause [seconds: int] {
  let due = (sys host).uptime + $seconds * 1sec
  while (sys host).uptime < $due { sleep ([10sec ($due - (sys host).uptime)] | math min) }
}

# Removes the files that left the settings. The directory holds nothing else
# but the hidden record of the renewal.
def retire [token: record] {
  if $token.files == [] { return }
  let names = $token.files | get name
  for file in (ls --short-names $token.directory | where type == file and name not-in $names) {
    rm --force ($token.directory | path join $file.name)
  }
}

# The record of the token that the files hold, if it has these settings and
# has not expired. A file that left the settings does not count.
def kept [token: record, renewed: path] {
  if $token.files == [] or ($token.files | any {|file| not ($token.directory | path join $file.name | path exists) }) { return }
  try {
    let record = open --raw $renewed | from json
    let files = $record.settings.files | where name in ($token.files | get name)
    let settings = $record.settings | update files $files
    if $record.version == 1 and $settings == $token and $record.expires_at > (date now | into int) // 1_000_000_000 { $record }
  } catch { null }
}

# A request of the client's, which names itself in it without a secret.
def ask [token: record, secret: any, endpoint: string, fields: record] {
  if $secret == null {
    (http post --full --allow-errors --max-time 20sec --content-type application/x-www-form-urlencoded
      $endpoint ($fields | merge {client_id: $token.clientId}))
  } else {
    (http post --full --allow-errors --max-time 20sec --content-type application/x-www-form-urlencoded
      --user (form-encoded $token.clientId) --password (form-encoded $secret) $endpoint $fields)
  }
}

# RFC 6749 §2.3.1 has a client form-encode its credentials for HTTP Basic,
# and issuers decode them. Unreserved characters stay as they are, as common
# clients leave them.
def form-encoded [text: string] {
  $text | split chars | each {|char| if $char =~ '^[A-Za-z0-9._~-]$' { $char } else { $char | url encode --all } } | str join
}

def granted [response: record] {
  if $response.status != 200 { error make {msg: $"($response.status) ($response.body | to json --raw)"} }
  $response.body
}

# What an error says. Of a failed request, its message says only "I/O error",
# and its labels why.
def cause [error: record] {
  [$error.msg ...($error.details.labels.text | where $it != "")] | str join ": "
}

# The reason that the issuer names for a refusal, if it names one.
def refusal [response: record] {
  if ($response.body | describe | str starts-with record) { $response.body.error? | default "" } else { "" }
}

# A user confirms the machine once, in a browser on any device, and the
# refresh token that comes with their tokens gets the next ones.
def by-device [token: record, secret: any, provider: record] {
  let state = $env.STATE_DIRECTORY | path join login.json
  let exchange = $provider.token_endpoint
  # A refresh keeps the scopes and the audience that the login was given: a
  # login that was asked for otherwise is made anew.
  let request = $token | select issuer clientId parameters
  if ($state | path exists) and (open $state | get --optional request) != $request {
    print --stderr "the login that was kept was asked for with another issuer, client or parameters"
    rm --force $state
  }
  if ($state | path exists) {
    let kept = open $state | get refresh_token
    let response = ask $token $secret $exchange {grant_type: refresh_token, refresh_token: $kept}
    # Any other refusal may pass, and the login with it.
    if (refusal $response) == "invalid_grant" {
      print --stderr $"the login has ended: ($response.body | to json --raw)"
    } else {
      let answer = granted $response
      let reason = stranger $token $answer
      if $reason == null { return (remember $state $request $kept $answer) }
      print --stderr $"the login that was kept is not the expected user's: ($reason)"
      rm --force $state
    }
  }
  let device = granted (ask $token $secret $provider.device_authorization_endpoint $token.parameters)
  # A start does not wait for the user.
  tell --ready $"Confirm the code ($device.user_code) at ($device.verification_uri_complete? | default $device.verification_uri)"
  let expires = (date now) + ($device.expires_in? | default 600 | into int) * 1sec
  mut wait = $device.interval? | default 5
  loop {
    sleep ($wait * 1sec)
    # The code outlives a restart of the issuer. RFC 8628 §3.5 has the client
    # ask less often after a request that failed.
    let response = try {
      let response = ask $token $secret $exchange {grant_type: "urn:ietf:params:oauth:grant-type:device_code", device_code: $device.device_code}
      if $response.status >= 500 { granted $response }
      $response
    } catch {|error|
      print --stderr $"no answer from ($token.issuer) about the code: (cause $error)"
    }
    if $response == null {
      # The endpoint can have moved: a new code comes with a new discovery.
      if (date now) > $expires { error make {msg: "the code expired without an answer"} }
      $wait += 5
      continue
    }
    match (refusal $response) {
      "authorization_pending" => {}
      "slow_down" => { $wait += 5 }
      _ => {
        let answer = granted $response
        let reason = stranger $token $answer
        if $reason != null { error make {msg: $"the login is not the expected user's: ($reason)"} }
        return (remember $state $request null $answer)
      }
    }
  }
}

# What a user's ID token says, if the issuer gave one.
def told [answer: record] {
  let parts = $answer.id_token? | default "" | split row "."
  if ($parts | length) == 3 { $parts | get 1 | decode base64 --url --nopad | decode | from json } else { {} }
}

# Why the tokens are not the expected user's, if they are not: whoever
# confirms the code is the one that the machine then acts for.
def stranger [token: record, answer: record] {
  let claims = told $answer
  let wrong = $token.claims | transpose name value | where {|claim| ($claims | get --optional $claim.name) != $claim.value }
  if ($wrong | is-empty) { null } else { $"the ID token's ($wrong.0.name) is ($claims | get --optional $wrong.0.name | to json --raw)" }
}

# The refresh token for the next run. An issuer that gives no new one with
# the tokens leaves the earlier in use. Without any, the tokens still serve,
# and the user confirms again for the next. The file's format has a version.
def remember [state: path, request: record, kept: any, answer: record] {
  let next = $answer.refresh_token? | default $kept
  if $next == null {
    print --stderr "the issuer gave no refresh token, as it does for the scope offline_access: the next token needs the user again"
  } else {
    keep $state ({version: 1, request: $request, refresh_token: $next} | to json)
  }
  $answer
}

# In the journal, and in the unit's status for a user who does not read that.
# A unit of the notify type has started once it is told that it is ready.
def tell [message: string, --ready] {
  print $message
  try { ^systemd-notify ...(if $ready { [--ready] } else { [] }) $"--status=($message)" }
}

# A reader finds the earlier content or this, never a part of it. The file
# is replaced and not written to: after a restart, the service may be another
# user of the files' group, who may not write to what the earlier one left.
def keep [file: path, content: string] {
  rm --force $"($file).new"
  $content | save --raw $"($file).new"
  mv --force $"($file).new" $file
}
