# Read each sealed document once. Only the nonsecret reset ID contributes
# to the history origin; ordinary promotions preserve it.
def main [file: path] {
  let plan = open $file
  let sources = $plan.jobs | get reset | flatten | get file
    | append ($plan.jobs | get issuer | compact | each {|issuer| $issuer.file }) | uniq
    | reduce -f {} {|name, files| $files | insert $name (open $name) }
  $plan | update jobs ($plan.jobs | each {|job|
    let markers = $job.reset | each {|reset|
      $sources | get $reset.file | get -o $"($reset.key)_force_unencrypted"
    } | uniq | sort
    let entry = $job | reject reset | update origin ([$job.origin] | append $markers | str join '/')
    let issuer = $job.issuer
    if $issuer != null {
      if $entry.retainFor == 0 {
        return ($entry | update issuer {path: $entry.input, promoted: 0, lifetime: 0})
      }
      let sealed = $sources | get $issuer.file
      let metadata = $sealed | get -o $"($issuer.key)_generation_unencrypted"
      if ($metadata.history? | default false) {
        let promoted = $sealed | get -o $"($issuer.key)_previous_at_unencrypted"
        if $issuer.path == null or ($promoted | describe) != "int" or (not $issuer.public and not $metadata.retainPrivate) {
          error make {msg: $"Missing published history of ($issuer.key). Initialize the credential in its owning project."}
        }
        return ($entry | update issuer {path: $issuer.path, promoted: $promoted, lifetime: $metadata.retainFor})
      }
    }
    $entry | reject issuer
  }) | to json --raw | print
}
