# Copies the metrics files that sources declare into the directory that the
# collector reads, as <directory>/<source>/<name>.prom, every 10 seconds.
#
# A source owns its file. dd opens it without following a link and without
# waiting for a writer, and stops at the cap: one source can neither stop the
# copies of the others nor fill /run. A copy keeps the file's modification
# time, the only sign of a writer that has stopped. A file that is gone, no
# regular file, unreadable or too large removes its copy.

const block = 65536
const blocks = 1024

def copy [file: string, target: string]: nothing -> string {
  let partial = $"($target).new"
  try {
    rm --force $partial
    let type = $file | path type | default ""
    if $type != "file" {
      error make {msg: (if ($type | is-empty) { "absent" } else { $"a ($type), not a regular file" })}
    }
    let modified = ls --long --directory $file | get 0.modified
    let read = ^dd $"if=($file)" $"of=($partial)" iflag=nofollow,nonblock $"bs=($block)" $"count=($blocks)" status=none | complete
    if $read.exit_code != 0 {
      error make {msg: ($read.stderr | str trim)}
    }
    if (ls --directory $partial | get 0.size | into int) >= $block * $blocks {
      error make {msg: "64 MiB or larger"}
    }
    touch --modified --timestamp $modified $partial
    mv --force $partial $target
    "copied"
  } catch {|error|
    rm --force $partial $target
    $error.msg
  }
}

def main [directory: string, manifest: string] {
  let declared = open $manifest | transpose source files
  mkdir $directory
  # What an earlier configuration declared.
  for entry in (ls --all $directory) {
    let source = $entry.name | path basename
    let wanted = $declared | where source == $source
    if ($wanted | is-empty) {
      rm --force --recursive $entry.name
    } else {
      let names = $wanted | first | get files | columns | each {|name| $"($name).prom" }
      for copied in (ls --all $entry.name) {
        if ($copied.name | path basename) not-in $names {
          rm --force --recursive $copied.name
        }
      }
    }
  }
  mut states = {}
  loop {
    for entry in $declared {
      let target = $directory | path join $entry.source
      mkdir $target
      for file in ($entry.files | transpose name path) {
        let state = copy $file.path ($target | path join $"($file.name).prom")
        if ($states | get --optional $file.path) != $state {
          print $"($file.path) of ($entry.source): ($state)"
        }
        $states = $states | upsert $file.path $state
      }
    }
    sleep 10sec
  }
}
