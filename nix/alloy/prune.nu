# Removes, before Alloy starts, the state of components that its
# configuration no longer has: Alloy keeps the write-ahead log or the queue
# of a removed component for good. A component keeps its state in the
# directory named after it. A component that uses a storage component keeps
# it in a file of that component's directory, named
# <kind>_<type>_<component>, followed by _<signal> for an exporter's queue.
# A changed destination gets a separate queue or WAL. Keep the previous
# ones for rollback until the sink itself is removed.
def buffered-sink [id: string] {
  $id | parse --regex '^(?:prometheus\.remote_write|otelcol\.storage\.file)\.(?<sink>k_.+)_[0-9a-f]{16}$' | get --optional 0.sink
}

def main [storage: path, components: path] {
  let kept = open $components
  let sinks = $kept | each {|id| buffered-sink $id }
  for directory in (ls --all $storage | where type == dir) {
    let name = $directory.name | path basename
    if $name == "remotecfg" {
      continue
    }
    if $name not-in $kept {
      if (buffered-sink $name) not-in $sinks {
        rm --recursive --permanent $directory.name
      }
    } else if ($name | str starts-with "otelcol.storage.file.") {
      for file in (ls --all $directory.name | where type == file) {
        let base = $file.name | path basename
        let suffixes = if ($base | str starts-with "exporter_") { [_logs _metrics _traces _profiles] } else { [""] }
        if not ($kept | any {|id| $suffixes | any {|suffix| $base | str ends-with $"_($id)($suffix)" } }) {
          rm --permanent $file.name
        }
      }
    }
  }
}
