const owner = 'io.idr.image.v1'
const source = 'io.idr.source.v1'
const claim = 'io.idr.pin.v1'
const pin = 'io.cri-containerd.pinned'
const managed = 'io.cri-containerd.image=managed'
const staging = 'idr.invalid/import/'

def --wrapped images [args: list<string>, ...command: string] {
  let result = ^ctr ...$args images ...$command | complete
  if $result.exit_code != 0 {
    error make {msg: $"ctr ($args | str join ' ') images ($command | str join ' ') failed: ($result.stderr)"}
  }
  $result.stdout | lines
}

def listed [args: list<string>, filter: string] {
  let pattern = '^(?<ref>[a-z0-9\[][-a-zA-Z0-9.:_@/\[\]]+)\s+\S+\s+(?<digest>sha256:[0-9a-f]{64})\s'
  images $args ls $filter | parse -r $pattern
}

# Tagging copies labels. Only the import itself recorded the key of
# its own name and manifest.
def imported [args: list<string>, row: record, extra: string = ""] {
  let key = $"($row.ref)@($row.digest)" | hash sha256
  let filter = $'name==($row.ref),target.digest==($row.digest),labels."($owner)"==($key)($extra)'
  (images $args ls -q $filter) == [$row.ref]
}

def namespaces [socket: string] {
  let result = ^ctr -a $socket namespaces ls -q | complete
  if $result.exit_code != 0 { error make {msg: $result.stderr} }
  $result.stdout | lines
}

def digest-ref [tag: string, digest: string] {
  let repository = $tag | str replace -r ':[^:]+$' ''
  $"($repository)@($digest)"
}

# CRI sorts all names of a config ID together. An earlier digest can
# itself be declared, or pinned by somebody else for an offline start.
def protected-digest [plan: record, args: list<string>, ref: string] {
  let ns = $plan.namespaces."k8s.io"
  if $ref in $plan.pinned or $ref in ($ns.images | columns) { return true }
  for tag in $ns.repoDigestTags {
    let image = open ($ns.images | get $tag | path join image.json)
    if (digest-ref $tag $image.digest) == $ref { return true }
  }
  if (images $args ls -q $'name==($ref),labels."($pin)"==pinned') == [] { return false }
  # An old pin of our own can go in the deployment that retires it.
  let digest = $ref | split row '@' | last
  not (imported $args {ref: $ref, digest: $digest} $',labels."($claim)"==($digest)')
}

def visible [plan: record, ref: string, image: record, --repo-digest] {
  let start = date now
  let args = [-a $plan.socket -n k8s.io]
  let id = $image.id
  # Image volumes look up the config ID directly in containerd. UpdateImage
  # creates that alias when it restores the managed label. For pinned_images
  # it would also pin the alias permanently, so leave those names managed.
  let volume = $ref not-in $plan.pinned
  # CRI learns about imports asynchronously, independently of CNI readiness.
  # Other imports flush whole layers to the same disk meanwhile and can hold
  # up its metadata writes for seconds.
  for attempt in 1..300 {
    let result = ^crictl --config=/dev/null $"--runtime-endpoint=unix://($plan.socket)" $"--image-endpoint=($plan.imageServiceEndpoint)" inspecti -o json $ref | complete
    if $result.exit_code == 0 {
      let status = ($result.stdout | from json).status
      let digests = $status.repoDigests? | default []
      let names = ($status.repoTags? | default []) | append $digests
      if $status.id == $id and $ref in $names and ($status.pinned? | default false) {
        # ContainerStatus.imageRef uses the first repoDigest for the whole ID.
        if $repo_digest and not ($digests.0 | str ends-with $"@($image.digest)") {
          if not ($digests.0 | str starts-with $"($ref | split row '@' | first)@") or (protected-digest $plan $args $digests.0) {
            error make {msg: $"CRI reports ($digests.0) before ($ref) for image ID ($id). Keep one repository digest for a migration image."}
          }
          # A pull recorded the registry's manifest of the same image.
          images $args rm $digests.0 | ignore
        } else if not $volume or (images $args ls -q $"name==($id),target.digest==($image.digest)") == [$id] {
          if $attempt > 1 { print $"Waited ((date now) - $start) for CRI to report ($ref) after ($attempt) probes" }
          return
        }
      }
    }
    # CRI indexes by name. Repairing a shared blob through another name
    # can leave this one absent from CRI even after it passes images check.
    if $attempt == 1 {
      # A pull of the same image under another name points the alias at the
      # registry's manifest. CRI creates it again for the label's change.
      if $volume and (images $args ls -q $"name==($id),target.digest!=($image.digest)") == [$id] {
        images $args rm $id | ignore
      }
      let label = if $volume { "io.cri-containerd.image=" } else { $managed }
      images $args label $ref $label | ignore
    }
    sleep 100ms
  }
  error make {msg: $"CRI image ($ref) with ID ($id) is not ready on ($plan.imageServiceEndpoint)"}
}

def ready [args: list<string>, filter: string, ref: string, snapshotter: string] {
  (images $args check -q --snapshotter $snapshotter $filter) == [$ref]
}

def remove-stage [args: list<string>, name: string, digest: string, key: string] {
  let match = $'name==($name),target.digest==($digest)'
  if (images $args ls -q $'($match),labels."($owner)"==($key)' $'($match),labels."($source)"==($key)') == [$name] {
    images $args rm $name | ignore
  }
}

def clean-interrupted [socket: string] {
  # A rollback may no longer declare the namespace of an interrupted import.
  let pattern = '^idr\.invalid/import/(?<key>[0-9a-f]{64})@(?<digest>sha256:[0-9a-f]{64})$'
  for ns in (namespaces $socket) {
    let args = [-a $socket -n $ns]
    for name in (images $args ls -q $'labels."($owner)"') {
      for stage in ($name | parse -r $pattern) {
        remove-stage $args $name $stage.digest $stage.key
      }
    }
  }
}

def install [args: list<string>, ref: string, directory: path, ns: record, sandbox: bool, roots, tag?: string] {
  let image = open ($directory | path join image.json)
  let key = if $tag == null { $image.key } else { $"($ref)@($image.digest)" | hash sha256 }
  let target = $'target.digest==($image.digest),labels."($owner)"==($key)'
  let match = $"name==($ref),($target)"
  let exists = (images $args ls -q $match) == [$ref]
  # A pull through CRI replaces the record and its labels.
  let changed = not $exists and (images $args ls -q $"name==($ref)") == [$ref]
  if $changed and not $ns.cri {
    error make {msg: $"Refusing to replace foreign or changed image ($ref) with ($image.digest)"}
  }
  # These labels together prevent CRI from also pinning an image-ID alias
  # for the sandbox. Removing a pinned_images entry would leave that pin.
  let kind = if $sandbox { $"sandbox:($image.digest)" } else { $image.digest }
  let labels = if $ns.cri { [$managed $"($pin)=pinned" $"($claim)=($kind)"] } else { [] }
  # A missing config or manifest makes check itself fail. Retry only after
  # checking ownership above, then require a successful check below.
  let snapshotters = if $image.closure == "" { $ns.snapshotters } else { ["nix"] }
  let missing = $snapshotters | where {|snap|
    not $exists or not (try { ready $args $match $ref $snap } catch { false })
  }
  if ($missing | is-not-empty) {
    if (images $args ls -q $"name==($image.stage)" | is-not-empty) {
      error make {msg: $"Foreign staging reference for ($ref)"}
    }
    try {
      if $tag != null {
        # Local tagging copies labels. Give the digest its own claim before
        # publication, preserving the stage key across an interrupted relabel.
        images $args tag --local $tag $image.stage | ignore
        images $args label $image.stage $"($source)=($image.key)" $"($owner)=($key)" ...$labels | ignore
      } else {
        let flags = $labels | each {|label| [--label $label] } | flatten
        for snapshotter in $missing {
          # Transfer unpack forwards Nix layer annotations to the snapshotter.
          let mode = if $image.closure == "" { [--local] } else { [] }
          images $args import ...$mode --snapshotter $snapshotter --label $"($owner)=($key)" ...$flags ($directory | path join image.tar) | ignore
        }
      }
      let force = if $changed { [--force] } else { [] }
      if not $exists { images $args tag --local ...$force $image.stage $ref | ignore }
    } finally {|error|
      remove-stage $args $image.stage $image.digest $image.key
      if $error != null { error make $error }
    }
  }
  if $ns.cri and $exists {
    if (images $args ls -q $'($match),labels."($pin)"==pinned') != [$ref] or ($sandbox and (images $args ls -q $'($match),labels."($claim)"==($image.digest)') == [$ref]) {
      images $args label $ref ...$labels | ignore
    }
  }
  for snapshotter in $snapshotters {
    if not (ready $args $match $ref $snapshotter) {
      error make {msg: $"Image ($ref) does not have target ($image.digest) unpacked with ($snapshotter)"}
    }
  }
  if $image.closure != "" {
    let links = glob ($roots | path join '*' ($image.closure | path basename))
    if not ($links | any {|link| ($link | path expand) == $image.closure }) {
      error make {msg: $"Missing snapshot GC root for ($ref)"}
    }
  }
  $image
}

# Returns the references of CRI's namespace that keep their pin.
def prepare [plan: record, item: record] {
  let start = date now
  print $"Preparing ($item.ns) ($item.ref)"
  let args = [-a $plan.socket -n $item.ns]
  let image = install $args $item.ref $item.path $item.config ($item.ref == $plan.sandbox) $plan.roots
  print $"Prepared ($item.ns) ($item.ref) in ((date now) - $start)"
  let kept = if $item.ns == "k8s.io" { [$item.ref] } else { [] }
  if not $item.config.cri { return $kept }
  visible $plan $item.ref $image
  if $item.ref not-in $item.config.repoDigestTags { return $kept }
  let canonical = digest-ref $item.ref $image.digest
  install $args $canonical $item.path $item.config false $plan.roots $item.ref | ignore
  visible $plan $canonical $image --repo-digest
  $kept | append $canonical
}

def reconcile [plan: record] {
  clean-interrupted $plan.socket
  # References to the same image can share its repository digest and, in CRI,
  # the alias of its ID, so they take turns.
  let results = $plan.namespaces | transpose name config | each {|ns|
    $ns.config.images | transpose ref path | each {|item|
      {ns: $ns.name, config: $ns.config, ref: $item.ref, path: $item.path, id: (open ($item.path | path join image.json)).id}
    }
  } | flatten | group-by {|item| $"($item.ns) ($item.id)" } | values | par-each --threads 4 {|references|
    $references | each {|item|
      try {
        {kept: (prepare $plan $item)}
      } catch {|error|
        print -e $"Preparing ($item.ns) ($item.ref) failed: ($error.msg)"
        {failed: $"($item.ns) ($item.ref)"}
      }
    }
  } | flatten
  let failed = $results | get -o failed | compact
  if ($failed | is-not-empty) { error make {msg: $"Images are not ready: ($failed | str join ', ')"} }
  let keep = $plan.pinned | append ($results | get -o kept | flatten)

  # Images of native clients go once undeclared. A rollback imports them
  # again, and containers keep their snapshots.
  for ns in (namespaces $plan.socket) {
    if $plan.cri and $ns == "k8s.io" { continue }
    let args = [-a $plan.socket -n $ns]
    let declared = $plan.namespaces | get -o $ns | get -o images | default {} | columns
    for row in (listed $args $'labels."($owner)"') {
      if $row.ref in $declared or ($row.ref | str starts-with $staging) { continue }
      if (imported $args $row) { images $args rm $row.ref | ignore }
    }
  }

  # Release a previous pin and leave the image to kubelet's collection.
  # Drop the claim with the pin so a later manual pin stays.
  let args = [-a $plan.socket -n k8s.io]
  for row in (listed $args $'labels."($claim)",labels."($pin)"==pinned') {
    if $row.ref in $keep { continue }
    let claimed = $',labels."($pin)"==pinned,labels."($claim)"=='
    # On rollback, CRI would pin a cached sandbox and create an unowned
    # pinned ID alias before we could restore the original claim.
    if (imported $args $row $"($claimed)sandbox:($row.digest)") {
      images $args rm $row.ref | ignore
    } else if (imported $args $row $"($claimed)($row.digest)") {
      images $args label $row.ref $"($pin)=" $"($claim)=" | ignore
    }
  }
}

# The unit's cgroup counts the importer and its clients, not containerd,
# which also serves running Pods during an import.
def cpu-usec [] {
  try {
    let group = open --raw /proc/self/cgroup | lines | parse "0::{group}" | get 0.group
    open --raw $"/sys/fs/cgroup($group)/cpu.stat" | lines | parse "usage_usec {usec}" | get 0.usec | into int
  }
}

def main [inventory: path] {
  let start = date now
  let before = cpu-usec
  let plan = open $inventory
  try {
    reconcile $plan
  } finally {|error|
    try {
      let after = cpu-usec
      print ({
        event: "idr-containerd-images"
        images: ($plan.namespaces | values | reduce --fold 0 {|ns, count| $count + ($ns.images | columns | length) })
        seconds: (((date now) - $start) / 1sec)
        cpu_seconds: (if $before != null and $after != null { ($after - $before) / 1_000_000 })
        failed: ($error != null)
      } | to json -r)
    }
    if $error != null { error make $error }
  }
}
