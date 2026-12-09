# `idr-valkey-cli <service> [--sentinel|--cluster] ...`: valkey-cli as the
# service's local administrator, on the server's or the Sentinel's socket,
# or as the members' user in the service's workload, for valkey-cli's cluster
# manager.
{
  lib,
  writers,
  util-linux,
  valkey,
}:
writers.writeNuBin "idr-valkey-cli" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [valkey util-linux])];
} ''
  # Run valkey-cli as the local administrator of a Valkey service on this
  # machine, or of its Sentinel, or valkey-cli's cluster manager.
  def --wrapped main [
    service: string # The Valkey service, as in system.services.
    --sentinel # Connect to the service's Sentinel instead of its server.
    --cluster # Run `valkey-cli --cluster` in the service's workload, as the members' user idr, with the given arguments.
    ...arguments: string # valkey-cli's arguments, such as a command.
  ] {
    let runtime = if $sentinel { $"/run/valkey/($service)-sentinel" } else { $"/run/valkey/($service)" }
    let socket = if $sentinel { "sentinel.sock" } else { "valkey.sock" }
    let password = $"($runtime)/local-password"
    if not ($password | path exists) {
      error make {msg: $"($service) runs no Valkey (if $sentinel { 'Sentinel' } else { 'server' }) here."}
    }
    if $cluster {
      # The workload's network and names, which reach every member.
      let declaration = open $"/etc/system-services/($service)/valkey.json"
      let members = open --raw $declaration.passwords | from json | get ($declaration.members | first) | str trim --right
      let pid = systemctl show $"($service).service" --property=MainPID --value
      with-env {VALKEYCLI_AUTH: $members} {
        exec nsenter $"--target=($pid)" --net --mount -- valkey-cli --user idr --cluster ...$arguments
      }
    }
    with-env {VALKEYCLI_AUTH: (open --raw $password)} {
      exec valkey-cli -s $"($runtime)/($socket)" --user idr-local ...$arguments
    }
  }
''
