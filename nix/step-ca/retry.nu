# The loop beside step-ca. step-ca disables a provisioner that fails to
# initialize, as an OIDC one does whose identity provider it did not reach at
# its start, and tries again only at a reload: this reloads it while one is
# disabled.
def disabled [port: int] {
  mut cursor = ""
  loop {
    let query = {limit: 100, cursor: $cursor} | url build-query
    let listed = http get --insecure --max-time 5sec $"https://localhost:($port)/provisioners?($query)"
    if ($listed.provisioners? | default [] | any {|provisioner| $provisioner.state? == "Uninitialized" }) {
      return true
    }
    $cursor = $listed.nextCursor? | default ""
    if $cursor == "" { return false }
  }
}

def main [port: int, unit: string] {
  loop {
    sleep 30sec
    if (try { disabled $port } catch { false }) {
      let pid = ^systemctl show --property=MainPID --value $unit | str trim
      if $pid != "0" {
        print "Reloading step-ca, which disabled a provisioner"
        ^kill -s HUP $pid
      }
    }
  }
}
