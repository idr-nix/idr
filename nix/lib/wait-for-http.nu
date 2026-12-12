# Waits until a service answers its health check, and gives up as soon as its
# process has gone, so that a start that fails ends at once and systemd
# tries again after RestartSec. curl makes the request: Nushell's client does
# not reach an IPv6 literal such as http://[::1]:4042/ready.
def main [pid: int, curl: path, name: string, url: string] {
  loop {
    if not ($"/proc/($pid)" | path exists) {
      print --stderr $"($name) stopped before it answered its health check."
      exit 1
    }
    if (^$curl --silent --fail --max-time 1 --output /dev/null $url | complete).exit_code == 0 {
      exit 0
    }
    sleep 500ms
  }
}
