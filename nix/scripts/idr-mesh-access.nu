# Only the operator signs. Machines receive their public envelopes and
# present them under their own etcd identities.
use idr-sops-stage.nu [checked]

def positive [n: any] { ($n | describe) == "int" and $n > 0 }

def validate [machine: string, grant: record] {
  let services = [$grant.read $grant.write]
  if ($grant | columns | sort) != [cluster ipv6Prefix machine read user write] or $grant.machine != $machine or $machine !~ '^[0-9a-f]{12}$' or (
    [$grant.user $grant.cluster $grant.ipv6Prefix] | any {|s| ($s | describe) != "string" or ($s | is-empty) or $s =~ '[[:cntrl:]]' }
  ) or $grant.ipv6Prefix !~ '^fd[0-9a-f]{2}(:[0-9a-f]{4}){2}$' or (
    $services | any {|ids| ($ids | describe) !~ '^list' or ($ids | any {|id|
      ($id | describe) != "string" or $id !~ '^[0-9a-f]{12}$'
    }) }
  ) or (($services | flatten | uniq | length) != (($grant.read | length) + ($grant.write | length))) {
    error make {msg: $"Invalid mesh access declaration for ($machine)"}
  }
}

# Preserve the last generation of a retired enrollment without keeping
# its signed grant in the current checkout. Re-enrollment advances it.
export def mesh-access-plan [rule: record, metadata: record, active: bool] {
  if $rule.meshAccess? == null and not $active { return null }
  let field = $"($rule.key)_access_unencrypted"
  let saved = $metadata | get -o $field
  if $rule.generate.ssh?.type? != "ed25519" or (not ($rule.file | str ends-with ".enc.json")) {
    error make {msg: "Mesh access signing needs an Ed25519 key in a JSON SOPS file"}
  }
  if $active != ($saved != null) or ($active and $saved.version? != 1) {
    error make {msg: $"Missing or unexpected ($field) in ($rule.file). Restore the original signing state."}
  }
  let desired = $rule.meshAccess? | default {}
  let prior = if $active { $saved.declarations } else { {} }
  mut retired = if $active { $saved.retired } else { {} }
  for id in ($retired | columns) {
    if $id in $prior or $id !~ '^[0-9a-f]{12}$' or not (positive ($retired | get $id)) {
      error make {msg: $"Invalid retired mesh generation for ($id)"}
    }
  }
  mut pending = {}
  for id in ($prior | columns) {
    let old = $prior | get $id
    let payload = $old.payload | from json
    if $old.version != 1 or $payload.version != 1 or $payload.grant.machine != $id or $id !~ '^[0-9a-f]{12}$' or not (positive $payload.generation) {
      error make {msg: $"Invalid signed mesh generation for ($id)"}
    }
    if $id not-in $desired {
      $retired = $retired | insert $id $payload.generation
    } else if ($desired | get $id) != $payload.grant {
      $pending = $pending | insert $id ($payload.generation + 1)
    } else if ($old.signature? | default "") !~ '^-----BEGIN SSH SIGNATURE-----' or ($payload | columns | sort) != [generation grant version] {
      $pending = $pending | insert $id $payload.generation
    }
  }
  for id in ($desired | columns) {
    validate $id ($desired | get $id)
    if $id not-in $prior {
      let last = $retired | get -o $id | default 0
      $pending = $pending | insert $id ($last + 1)
      $retired = $retired | reject -o $id
    }
  }
  # A merge can lose a single declaration while leaving the authority
  # and its other signatures intact. Do not restart its sequence at one.
  let fresh = $pending | items {|id, generation| if $generation == 1 { $id } } | compact
  if $active and ($fresh | is-not-empty) {
    for ref in ["HEAD" ""] {
      let tracked = git show $"($ref):($rule.file)" | complete
      if $tracked.exit_code == 0 {
        let past = $tracked.stdout | from json | get -o $field
        if $past != null and ($fresh | any {|id| $id in $past.declarations or $id in $past.retired }) {
          error make {msg: $"Missing tracked mesh generation in ($rule.file). Restore the original signing state."}
        }
      }
    }
  }
  let changed = not $active or ($pending | is-not-empty) or ($prior | columns | length) != ($desired | columns | length)
  {field: $field, changed: $changed, pending: $pending, retired: $retired, prior: $prior, desired: $desired}
}

export def sign-mesh-access [plan: record, directory: path, signer: record, replace: bool] {
  let key = $directory | path join "issuer.key"
  $signer.private | save --raw $key
  let declarations = $plan.desired | transpose id grant | each {|entry|
    let id = $entry.id
    let old = $plan.prior | get -o $id
    let pending = $plan.pending | get -o $id
    if $pending == null and not $replace { return {id: $id, envelope: $old} }
    # Sign only the evaluated grant, even when replacing the authority.
    let generation = if $pending == null { $old.payload | from json | get generation } else { $pending }
    let payload = {version: 1, generation: $generation, grant: $entry.grant} | to json --raw
    let signature = $payload | ^ssh-keygen -q -Y sign -f $key -n idr-mesh-access-v1 | complete
      | checked $"Signing mesh access for ($id)"
    {id: $id, envelope: {version: 1, payload: $payload, signature: $signature}}
  }
  {version: 1, declarations: (if ($declarations | is-empty) { {} } else { $declarations | transpose -rd }), retired: $plan.retired}
}
