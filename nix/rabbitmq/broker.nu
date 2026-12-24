# How far a clustered broker has booted. Its seed is only saved once it no
# longer needs a serving peer, so without one the broker never ran.
def boot-state [runtime: path, program: string, ...arguments: string] {
  if not ($runtime | path join seed | path exists) { return "waiting" }
  let state = ^$program ...$arguments eval "rabbit_boot_state:get()." | complete
  if $state.exit_code == 0 { $state.stdout | str trim } else { "unreachable" }
}
