# The command line of a tool that rotates values: of $tool, which the shell
# knows as $name. Both are set where this file is sourced.
use idr-common.nu [lab]

def --wrapped main [...args: string] {
  let help = [--help -h] | any {|flag| $flag in $args }
  if "--lab" in $args and not $help {
    exec idr-with-lab $name ...($args | where $it != "--lab")
  }
  if (lab) or $help or "--initialize" in $args {
    exec idr-with-project-lock $tool ...$args
  }
  # Lab machines meet the changes that their machines meet: the same command
  # then runs for lab files, where it replaces what this run has replaced,
  # whatever its date, and what is due of the lab's own. It holds no lock of
  # this run.
  let report = mktemp --tmpdir idr-rotated.XXXXXXXXXX
  let status = try {
    with-env {IDR_ROTATED: $report} { ^idr-with-project-lock $tool ...$args }
    0
  } catch {|error|
    if $error.exit_code? == null {
      rm --force $report
      error make $error
    }
    $error.exit_code
  }
  let rotated = open --raw $report | lines | each {|line| $line | from json }
  rm --force $report
  # A run that fails has still replaced what it reports.
  if $status != 0 and ($rotated | is-empty) { exit $status }
  let asked = $rotated | any {|value| $value.change == "lab" }
  let follow = $rotated | where change != "lab" | reduce --fold {} {|value, all| $all | upsert $value.name $value.change }
  # A sweep replaces more values than an environment variable can name.
  let followed = mktemp --tmpdir idr-followed.XXXXXXXXXX
  $follow | to json --raw | save --force $followed
  let lab_status = try {
    with-env (if $asked { {} } else { {IDR_LAB_FOLLOW: $followed} }) { ^idr-with-lab $name ...$args }
    0
  } catch {|error|
    if $error.exit_code? == null {
      rm --force $followed
      error make $error
    }
    $error.exit_code
  }
  rm --force $followed
  if $lab_status != 0 and ($follow | is-not-empty) {
    # A later run finds nothing of this project's own due, so it follows
    # nothing.
    print --stderr $"($name): the values of this project were replaced, their lab values were not. Run ($name) --lab with the same arguments, and with --force for a lab value that is not due itself."
  }
  exit (if $status != 0 { $status } else { $lab_status })
}
