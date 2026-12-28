# The backup loop beside a PostgreSQL member. On the primary, as soon as the
# member becomes it and then every five minutes, it creates the stanza once
# in each timeline and in each repository that lacks it, and takes in each
# repository the backup that is due by the age of its latest ones: a new
# primary continues where the last stopped, and a member that was down
# catches up. It writes the backups' metrics for the collector.

def main [file: path] {
  # The timeline in which the stanza was created.
  mut stanza: any = null
  loop {
    let member = open $file
    let status = if $member.api == null { {role: "primary", timeline: 0} } else {
      try { http get --max-time 5sec $"($member.api)/patroni" } catch { null }
    }
    if $status.role? == "primary" {
      let before = try { info $member.major } catch {|error| print --stderr $error.msg; null }
      # After a major upgrade, the stanza takes the data's new version and
      # system ID. Another system of the same major stays refused.
      if $before != null and $before.older {
        let result = ^pgbackrest stanza-upgrade | complete
        if $result.exit_code != 0 { print --stderr $result.stderr }
      }
      # Status 1 or 3: a repository that the configuration adds lacks the
      # stanza.
      if $before != null and ($stanza != $status.timeline? or ($before.repos | any { $in.status.code in [1 3] })) {
        let result = ^pgbackrest stanza-create | complete
        if $result.exit_code == 0 { $stanza = $status.timeline? } else { $stanza = null; print --stderr $result.stderr }
      }
      # With any other status, as 99 for a repository that cannot be read, the
      # report lacks backups that exist. A full one would expire them.
      let unreadable = $before.repos? | default [] | where status.code not-in [0 1 2 3]
      for repo in $unreadable { print --stderr $"No backup to repository ($repo.key): ($repo.status.message)" }
      let taken = if $before == null { [] } else {
        $before.repos | where status.code in [0 1 2 3] | each {|repo|
          let due = due ($before.backups | where repo == $repo.key) $member.backup.every
          if $due != null { ^pgbackrest backup $"--repo=($repo.key)" $"--type=($due)" | complete }
        }
      }
      for result in ($taken | where exit_code != 0) { print --stderr $result.stderr }
      let failing = $stanza == null or $before == null or ($unreadable | is-not-empty) or ($taken | any { $in.exit_code != 0 })
      let after = if ($taken | is-empty) { $before } else { try { info $member.major } catch { $before } }
      write-metrics $member.backup.metrics ($after.backups? | default []) $failing
      sleep 5min
    } else {
      rm --force $member.backup.metrics
      sleep 10sec
    }
  }
}

# The stanza's repositories, as pgBackRest reports them with their key and
# status, its backups, as `{repo, type, stop}` with the time in seconds, and
# whether a repository holds the stanza of a major older than `major`.
def info [major: string] {
  let result = ^pgbackrest info --output=json | complete
  if $result.exit_code != 0 {
    error make {msg: $result.stderr}
  }
  let stanza = $result.stdout | from json | get 0? | default {}
  # A stanza retains older database IDs after stanza-upgrade. Only the
  # latest ID in each repository can supply a base backup for this major.
  let latest = $stanza.db? | default [] | group-by --to-table repo-key | each { $in.items | sort-by id | last }
  {
    repos: ($stanza.repo? | default [])
    backups: ($stanza.backup? | default [] | each {|backup|
      if ($latest | any {|db| $db.repo-key == $backup.database.repo-key and $db.id == $backup.database.id and $db.version == $major }) {
        {repo: $backup.database.repo-key, type: $backup.type, stop: $backup.timestamp.stop}
      }
    })
    older: ($latest | any {|db| ($db.version | into int) < ($major | into int) })
  }
}

# The backup that is due: a full one when the latest full one is older than
# its age, else a differential one when the latest full or differential one
# is older than its age, else an incremental one by the latest of any type.
def due [backups: list, every: record] {
  let now = date now | into int | $in // 1_000_000_000
  let age = {|types| $now - ($backups | where type in $types | get stop | append 0 | math max) }
  if ($backups | where type == "full" | is-empty) or ($every.full != null and (do $age [full]) >= $every.full) {
    "full"
  } else if $every.diff != null and (do $age [full diff]) >= $every.diff {
    "diff"
  } else if $every.incr != null and (do $age [full diff incr]) >= $every.incr {
    "incr"
  } else {
    null
  }
}

def write-metrics [file: path, backups: list, failing: bool] {
  let ends = $backups | sort-by --reverse stop | uniq-by repo type | sort-by repo type | each {|backup|
    $"idr_postgresql_backup_end_seconds{repo=\"($backup.repo)\",type=\"($backup.type)\"} ($backup.stop)"
  }
  let lines = [
    "# HELP idr_postgresql_backup_end_seconds When the latest backup of the type in the repository ended, in seconds since the epoch."
    "# TYPE idr_postgresql_backup_end_seconds gauge"
    ...$ends
    "# HELP idr_postgresql_backup_failing 1 when the primary's last attempt to back up failed."
    "# TYPE idr_postgresql_backup_failing gauge"
    $"idr_postgresql_backup_failing ($failing | into int)"
  ]
  let temporary = $"($file).tmp"
  $lines | str join "\n" | $in + "\n" | save --force $temporary
  mv --force $temporary $file
}
