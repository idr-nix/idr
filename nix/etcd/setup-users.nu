def checked [operation: string] {
  let result = $in
  if $result.exit_code != 0 {
    print --stderr $result.stderr
    error make {msg: $"etcdctl ($operation) failed"}
  }
  $result.stdout
}

def --wrapped ectl [...args: string] {
  ^etcdctl ...$args | complete | checked ($args | str join " ")
}

def password [credential: string] {
  let value = (open --raw ($env.CREDENTIALS_DIRECTORY | path join $credential)
    | str replace --regex '[\r\n]+$' '')
  # etcdctl's noninteractive password reader consumes one whitespace-delimited token.
  if ($value | is-empty) or ($value =~ '\s') or ($value | str contains (char nul)) {
    error make {msg: $"Password credential ($credential) must be nonempty and contain no whitespace or NUL bytes"}
  }
  $value
}

def set-password [operation: string, user: string, value: string] {
  $value | ^etcdctl user $operation --interactive=false -- $user
    | complete | checked $"user ($operation) ($user)" | ignore
}

# The root password that last worked, kept until the machine reboots.
def remembered [] {
  $env.RUNTIME_DIRECTORY | path join root-password
}

# Returns on any answer, including a refused password, and on a TLS error.
def await-quorum [] {
  loop {
    let check = (^etcdctl user get root | complete)
    if $check.exit_code == 0 or not ($check.stderr =~ 'context deadline exceeded|no leader|request timed out') or ($check.stderr =~ 'tls: |x509: ') {
      return
    }
    print --stderr $check.stderr
    sleep 2sec
  }
}

def refused [] {
  $in.exit_code != 0 and ($in.stderr =~ 'authentication failed, invalid user ID or password')
}

# When etcd refuses the configured root password, sets it with a former one:
# the one that last worked, or the machine's previous one, which survives a
# reboot.
def rotate-root [root_password: string] {
  if not (^etcdctl user get root | complete | refused) { return }
  let former = ([(remembered) ($env.CREDENTIALS_DIRECTORY | path join root-password-previous)]
    | where {|file| $file | path exists })
  for file in $former {
    let password = (open --raw $file | decode utf-8 | str replace --regex '[\r\n]+$' '')
    let change = (with-env {ETCDCTL_PASSWORD: $password} {
      $root_password | ^etcdctl user passwd --interactive=false -- root | complete
    })
    if not ($change | refused) {
      $change | checked "user passwd root" | ignore
      return
    }
  }
  error make {msg: "etcd refuses the root password, the one that last worked since boot and the machine's previous one: set the configured one once with etcdctl user passwd root"}
}

# Match etcd's bytewise prefix boundary without decoding that boundary as Unicode.
def prefix-end [key: binary] {
  mut index = ($key | bytes length) - 1
  while $index >= 0 {
    let byte = ($key | bytes at $index..$index | into int)
    if $byte < 255 {
      return ([($key | bytes at 0..<$index) ($byte + 1 | into binary --compact)] | bytes collect)
    }
    $index -= 1
  }
  0x[00]
}

def desired-permission [permission: record] {
  let is_key = ($permission.target | describe) == "string"
  let key = (if $is_key { $permission.target } else { $permission.target.from } | into binary)
  {
    key: (if ($key | is-empty) { 0x[00] } else { $key })
    range_end: (if $permission.prefix {
      prefix-end $key
    } else if $is_key {
      0x[]
    } else {
      # etcd writes a range without an end as the end 0.
      if $permission.target.to == null { 0x[00] } else { $permission.target.to | into binary }
    })
    access: $permission.access
    declaration: $permission
  }
}

def stored-permission [permission: record] {
  {
    key: ($permission.key | decode base64)
    range_end: ($permission.range_end? | default "" | decode base64)
    access: ([read write readwrite] | get ($permission.permType? | default 0))
  }
}

def same-range [left: record, right: record] {
  $left.key == $right.key and $left.range_end == $right.range_end
}

def revoke-permission [role: string, permission: record] {
  let key = if $permission.key == 0x[00] { "" } else { $permission.key | decode utf-8 }
  if $permission.range_end == 0x[00] {
    ectl role revoke-permission --from-key -- $role $key | ignore
  } else if $permission.range_end == (prefix-end $permission.key) {
    # --prefix also handles range boundaries that are not valid UTF-8.
    ectl role revoke-permission --prefix -- $role $key | ignore
  } else {
    let end = if ($permission.range_end | is-empty) { [] } else { [($permission.range_end | decode utf-8)] }
    ectl role revoke-permission -- $role $key ...$end | ignore
  }
}

def grant-permission [role: string, permission: record] {
  let is_key = ($permission.target | describe) == "string"
  let flags = if $permission.prefix {
    ["--prefix"]
  } else if not $is_key and $permission.target.to == null {
    ["--from-key"]
  } else {
    []
  }
  let target = if $is_key {
    [$permission.target]
  } else {
    [$permission.target.from $permission.target.to] | compact
  }
  ectl role grant-permission ...$flags -- $role $permission.access ...$target | ignore
}

# Only the signed controller owns these exact service ranges. Preserve
# them across a static pass and during adoption by an existing machine.
def mesh-permission [role: record, permission: record] {
  if $role.meshAccess? == null or $permission.range_end != (prefix-end $permission.key) { return false }
  let prefix = $"/idr/mesh/($role.meshAccess.ipv6Prefix)/services/"
  let path = $permission.key | decode utf-8
  ($path | str starts-with $prefix) and (($path | str substring ($prefix | str length)..) =~ '^[0-9a-f]{12}/$')
}

# Only the controller writes the roster. Keep withdrawn accounts as
# negative generations so an older deployment cannot reinstate them.
def enrollment [root: string, accounts: record, users: list] {
  let path = $"($root)accounts"
  let stored = (ectl get $path | from json | get -o kvs | default [] | get -o 0)
  let prior_roster = if $stored == null { {epochs: {}, permit: 0} } else { $stored.value | decode base64 | decode utf-8 | from json }
  let old = $prior_roster.epochs
  mut next = $old
  for item in ($old | transpose name generation) {
    if $item.name not-in $accounts and $item.generation >= 0 {
      $next = $next | upsert $item.name (-1 - $item.generation)
    }
  }
  for item in ($accounts | transpose name identity) {
    let n = $item.identity.epoch
    let prior = ($old | get -o $item.name)
    if $prior != null and ($n < $prior or ($prior < 0 and $n < (0 - $prior))) {
      error make {msg: $"Refusing an older registration epoch for ($item.identity.user)"}
    }
    if $prior != null and $n != $prior and $item.identity.alternate != null {
      let pair = ($users | where {|u| $u.name in [$item.identity.user $item.identity.alternate] })
      if ($pair | length) != 2 or $pair.0.password != $pair.1.password {
        error make {msg: $"Withdraw the old password of ($item.identity.user) on both logins before advancing its registration epoch"}
      }
    }
    $next = $next | upsert $item.name $n
  }
  # An older deployment can still be running with longer permits.
  let ttl = ($accounts | values | get leaseTTLSeconds | math max)
  let permit = ([$prior_roster.permit ($ttl // 2 + 1) 7] | math max)
  let roster = {epochs: $next, permit: $permit}
  {root: $root, key: $path, accounts: $next, revision: ($stored.mod_revision? | default 0),
    changed: ($roster != $prior_roster), roster: $roster}
}

def lease-hex [id: int] { $id | format number | get lowerhex | str replace '0x' '' }

def compare-put [key: string, revision: int, value: string] {
  let test = 'mod("' + $key + '") = "' + ($revision | into string) + '"'
  let write = 'put ' + $key + ' ' + $value
  let result = ([$test "" $write "" "" ""] | str join (char newline)
    | ^etcdctl txn | complete | checked "publish mesh registration epochs" | from json)
  $result.succeeded? | default false
}

def settle-enrollment [plan: record] {
  if $plan.changed {
    if not (compare-put $plan.key $plan.revision ($plan.roster | to json --raw | to json --raw)) {
      let stored = (ectl get $plan.key | from json | get kvs.0.value | decode base64 | decode utf-8 | from json)
      if $stored != $plan.roster { error make {msg: "Concurrent change to mesh registration epochs"} }
    }
  }

  # Repeat after an interrupted cutover. Unknown keys cannot name a
  # lease to revoke. Only the lease number returned by etcd counts.
  let prefix = $"($plan.root)proofs/"
  let stale = (ectl get --prefix $prefix | from json | get -o kvs | default [] | each {|item|
    let path = ($item.key | decode base64 | decode utf-8)
    let parts = ($path | str substring ($prefix | str length).. | split row "/")
    if ($parts | length) == 3 and $item.lease? != null and $parts.2 == ($item.lease | into string) {
      let current = ($plan.accounts | get -o $parts.0)
      if $current == null or $current < 0 or ($current | into string) != $parts.1 { $item.lease }
    }
  } | uniq)
  # Revoking a lease can leave a singleton or application using the
  # remainder of its last local permit. Hold new acquisitions throughout
  # cleanup, even across a crash. Only the latest writer can end the hold.
  let fence = $"($plan.root)fence"
  let revision = if ($stale | is-empty) {
    let interrupted = (ectl get $fence | from json | get -o kvs | default [] | get -o 0)
    if $interrupted == null or $interrupted.lease? != null { return }
    $interrupted.mod_revision
  } else {
    ectl put $fence closing | from json | get header.revision
  }
  for id in $stale {
    let revoke = (^etcdctl lease revoke (lease-hex $id) | complete)
    if $revoke.exit_code != 0 and $revoke.stderr !~ "requested lease not found" {
      $revoke | checked "withdraw mesh lease" | ignore
    }
  }
  let release = (ectl lease grant ($plan.roster.permit | into string) | from json | get ID | lease-hex $in)
  compare-put $fence $revision ("cooldown --lease=" + $release) | ignore
}

def main [settings: path, observer?: path] {
  let rbac = (open $settings)
  let root_password = (password root-password)
  # Validate all credentials before changing the cluster. Move the current
  # password onto the other login first, even if its last overlap is ongoing.
  let users = ($rbac.users | transpose name value | sort-by {|u| $u.value.primary } | each {|user|
    {name: $user.name, roles: $user.value.roles, password: (password $user.value.password)}
  })

  $env.ETCDCTL_USER = "root"
  $env.ETCDCTL_PASSWORD = $root_password
  if $env.IDR_ETCD_AWAIT_QUORUM? != null { await-quorum }
  rotate-root $root_password
  # The client tolerates disabled authentication; enabled clusters require root here.
  let status = (ectl auth status | from json)
  if not ($status.enabled? | default false) {
    let users = (ectl user list | from json | get users? | default [])
    if "root" not-in $users {
      set-password add root $root_password
    } else {
      # An earlier bootstrap may have added root with another password.
      set-password passwd root $root_password
    }
    let roles = (ectl role list | from json | get roles? | default [])
    if "root" not-in $roles {
      ectl role add root | ignore
    }
    let root_roles = (ectl user get root | from json | get roles? | default [])
    if "root" not-in $root_roles {
      ectl user grant-role root root | ignore
    }
    ectl auth enable | ignore
  }
  # Remember the root password once etcd has accepted it.
  ectl user get root | ignore
  let file = remembered
  $root_password | save --force $"($file).new"
  mv --force $"($file).new" $file

  let existing_users = (ectl user list | from json | get users? | default [])
  let existing_roles = (ectl role list | from json | get roles? | default [])

  let plans = ($rbac.registrations? | default {} | transpose prefix accounts | each {|p|
    enrollment $p.prefix $p.accounts $users
  })
  for user in ($existing_users | where {|user| $user != "root" and $user not-in $rbac.users }) {
    ectl user delete -- $user | ignore
  }
  for role in ($existing_roles | where {|role| $role != "root" and $role not-in $rbac.roles }) {
    ectl role delete -- $role | ignore
  }

  # A new epoch's write permission must never be granted to the old password.
  for user in $users {
    if $user.name not-in $existing_users {
      set-password add $user.name $user.password
    } else {
      # Each user may inspect itself, even without any assigned roles.
      let check = (with-env {ETCDCTL_USER: $user.name, ETCDCTL_PASSWORD: $user.password} {
        ^etcdctl user get -- $user.name | complete
      })
      if $check.exit_code != 0 {
        if $check.stderr =~ 'authentication failed, invalid user ID or password' {
          set-password passwd $user.name $user.password
        } else {
          $check | checked $"checking password for ($user.name)" | ignore
        }
      }
    }
  }

  for role in ($rbac.roles | transpose name value) {
    if $role.name not-in $existing_roles {
      ectl role add -- $role.name | ignore
    }
    let desired = ($role.value.permissions | each {|permission| desired-permission $permission })
    let current = (ectl role get -- $role.name | from json | get perm? | default []
      | each {|permission| stored-permission $permission })

    for permission in $current {
      if not (mesh-permission $role.value $permission) and not ($desired | any {|candidate| same-range $candidate $permission }) {
        revoke-permission $role.name $permission
      }
    }
    for permission in $desired {
      if not ($current | any {|candidate|
        (same-range $candidate $permission) and $candidate.access == $permission.access
      }) {
        # Granting an existing range replaces its access mode in place.
        grant-permission $role.name $permission.declaration
      }
    }
  }

  for user in $users {
    let current_roles = (ectl user get -- $user.name | from json | get roles? | default [])
    for role in ($current_roles | where {|role| $role not-in $user.roles }) {
      ectl user revoke-role -- $user.name $role | ignore
    }
    for role in ($user.roles | uniq | where {|role| $role not-in $current_roles }) {
      ectl user grant-role -- $user.name $role | ignore
    }
  }
  for plan in $plans { settle-enrollment $plan }
  print "Reconciled etcd users and roles."
  if $observer != null {
    # The local agent may not yet have started. Never depend on its request.
    if $env.IDR_ETCD_AWAIT_QUORUM? != null {
      # On a clustered member ExecStartPost also watches for missing quorum.
      # The runtime directory survives restarts, so identify this run.
      $env.INVOCATION_ID | save --raw --force ($env.RUNTIME_DIRECTORY | path join reconciled)
    } else {
      ^systemd-notify --ready
    }
    exec $observer $settings
  }
}
