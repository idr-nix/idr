# Only the primary writes cluster state. A new primary applies its own
# declaration, which may be older during a rolling deployment.
def main [file: path] {
  # What the loop last applied, held in memory: after a start it applies
  # everything again.
  mut dynamic: any = null
  mut objects: any = null
  mut applied = date now
  mut dynamic_failing = false
  mut objects_failing = false
  loop {
    let member = open $file
    let status = try { http get --max-time 5sec $"($member.api)/patroni" } catch { null }
    if $status != null {
      if $status.role? == "primary" {
        let desired = {config: $member.dynamic, timeline: $status.timeline?}
        if $dynamic != $desired {
          $dynamic_failing = try {
            put-dynamic $member.api $member.dynamic
            false
          } catch {|error|
            print --stderr $"Writing the dynamic configuration failed: ($error.msg)"
            true
          }
          if not $dynamic_failing { $dynamic = $desired }
        }
        # Also hourly, which repairs changes made by hand, and on a new
        # timeline, after a failover or a restore.
        let passwords = try { read-passwords $member.objects.passwords } catch { null }
        let key = {objects: $member.objects, passwords: ($passwords | to json | hash sha256), timeline: $status.timeline?}
        if $key != $objects or ((date now) - $applied) > 1hr {
          let ok = $passwords != null and (apply-objects $member.objects $passwords ($objects.passwords? != $key.passwords))
          $objects_failing = not $ok
          if $ok {
            $objects = $key
            $applied = date now
          }
        }
      } else {
        $dynamic = null
        $dynamic_failing = false
        $objects = null
        $objects_failing = false
      }
      write-metrics $member $status ($dynamic_failing or $objects_failing)
    } else {
      $dynamic = null
      rm --force $member.metrics
    }
    sleep 10sec
  }
}

# Reconcile on takeover, restart and deployment. Between those events
# patronictl edit-config remains effective.
def put-dynamic [api: string, declared: record] {
  let current = http get --max-time 5sec $"($api)/config"
  let body = if ($current.pause? == true) { $declared | upsert pause true } else { $declared }
  if $current != $body {
    http put --max-time 10sec --content-type application/json $"($api)/config" ($body | to json) | ignore
  }
}

def read-passwords [files: record] {
  $files | transpose variable path | reduce --fold {} {|entry, passwords|
    $passwords | insert $entry.variable (open --raw $entry.path | str replace --regex '\n+$' '')
  }
}

def apply-objects [objects: record, passwords: record, changed: bool] {
  let result = with-env $passwords { ^psql --no-psqlrc --quiet --set $"passwords_changed=($changed)" --file $objects.script | complete }
  if $result.exit_code != 0 {
    print --stderr $"Applying the roles and databases failed: ($result.stderr)"
    return false
  }
  # Every database, also after one that fails, as one whose SQL waits for
  # its application's migrations.
  $objects.databases | transpose database sql | each {|entry|
    let result = with-env {PGDATABASE: $entry.database} { $entry.sql | ^psql --no-psqlrc --quiet --set ON_ERROR_STOP=1 --file - | complete }
    if $result.exit_code != 0 {
      print --stderr $"Applying the extensions and SQL of ($entry.database) failed: ($result.stderr)"
    }
    $result.exit_code == 0
  } | collect | all { $in }
}

# Patroni's metrics, the loops' and the archive's, written at once.
def write-metrics [member: record, status: record, failing: bool] {
  let patroni = try { http get --raw --max-time 5sec $"($member.api)/metrics" | lines } catch { [] }
  let archive = if $status.role? == "primary" {
    let result = ^psql --no-psqlrc --quiet --tuples-only --no-align --command "SELECT coalesce(last_failed_time > coalesce(last_archived_time, '-infinity'), false)::int FROM pg_stat_archiver" | complete
    if $result.exit_code == 0 {
      [
        "# HELP idr_postgresql_archive_failing 1 when the primary's last attempt to archive WAL failed."
        "# TYPE idr_postgresql_archive_failing gauge"
        $"idr_postgresql_archive_failing ($result.stdout | str trim)"
      ]
    } else { [] }
  } else { [] }
  let backup = try { open --raw $member.backup.metrics | lines } catch { [] }
  let lines = [
    "# HELP idr_postgresql_apply_failing 1 when the member's last attempt to apply the dynamic configuration, roles or databases failed."
    "# TYPE idr_postgresql_apply_failing gauge"
    $"idr_postgresql_apply_failing ($failing | into int)"
  ]
  let temporary = $"($member.metrics).tmp"
  $patroni | append $lines | append $archive | append $backup | str join "\n" | $in + "\n" | save --force $temporary
  mv --force $temporary $member.metrics
}
