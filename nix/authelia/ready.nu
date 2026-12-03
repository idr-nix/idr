# Waits until Authelia answers its health check, and gives up as soon as its
# process has gone, so that a start that fails ends at once and systemd
# tries again after RestartSec.
def main [pid: int, url: string] {
  loop {
    if not ($"/proc/($pid)" | path exists) {
      print --stderr "Authelia stopped before it answered its health check."
      exit 1
    }
    let answered = try { http get --max-time 1sec $url | ignore; true } catch { false }
    if $answered {
      exit 0
    }
    sleep 500ms
  }
}
