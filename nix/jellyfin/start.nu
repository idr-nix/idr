# Whether the full server answers. The one that runs during migrations
# reports "Degraded".
def healthy [plan: record] {
  let answer = (
    ^($plan.curl) -q --globoff --noproxy "*" --silent --fail --max-time 3 $"($plan.url)/health"
    | complete
  )
  $answer.exit_code == 0 and ($answer.stdout | str trim) == "Healthy"
}

def await-healthy [plan: record, alive: closure] {
  while not (healthy $plan) {
    if not (do $alive) {
      error make {msg: "Jellyfin stopped before it was ready."}
    }
    sleep 500ms
  }
}

def configure [plan: record] {
  for hook in $plan.prepare {
    ^$hook
  }
  open --raw ($env.RUNTIME_DIRECTORY | path join jellyfin-phase) | str trim
}

def running [server: int] {
  job list | where id == $server | is-not-empty
}

# `job kill` would not let Jellyfin close its database.
def stop [server: int, plan: record] {
  let pids = job list | where id == $server | each {|job| $job.pids } | flatten
  if ($pids | is-not-empty) {
    ^($plan.kill) -TERM ...$pids | complete | ignore
  }
  let deadline = (date now) + 2min
  while (running $server) {
    if (date now) > $deadline {
      error make {msg: "Jellyfin did not stop after its initial setup."}
    }
    sleep 200ms
  }
}

def main [] {}

# Write the configuration, and complete the setup wizard of a new server on
# loopback, so that nobody else can reach the wizard.
def "main prepare" [file: path] {
  let plan = open $file
  if (configure $plan) == "serve" { return }

  let argv = $plan.argv
  let server = job spawn {
    ^($argv | first) ...($argv | skip 1) o+e>| lines | each {|line| print --stderr $line } | ignore
  }
  try {
    await-healthy $plan {|| running $server }
    ^($plan.bootstrap)
    stop $server $plan
  } catch {|failure|
    stop $server $plan
    error make {msg: $"Jellyfin's initial setup failed: ($failure.msg)"}
  }

  if (configure $plan) != "serve" {
    error make {msg: "Jellyfin's setup wizard is still incomplete after the initial setup."}
  }
}

# Wait for the main process. Systemd does not interrupt ExecStartPost when
# that process exits.
def "main ready" [file: path] {
  await-healthy (open $file) {|| $"/proc/($env.MAINPID)" | path exists }
}
