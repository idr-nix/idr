# `idr-yugabytedb <service> <program> ...`: one of YugabyteDB's programs for
# the node of a cluster that runs on this machine, as root.
{
  writers,
  util-linux,
  systemd,
}:
writers.writeNuBin "idr-yugabytedb" {} ''
  # Run a YugabyteDB program of the node's release: yb-admin with the
  # cluster's masters and yb-ts-cli with the node's tablet server, in the
  # node's network; ysqlsh, ysql_dump and ysql_dumpall as yugabyte, the
  # superuser, over the node's socket.
  def --wrapped main [
    service: string # The node's service on this machine, as in system.services.
    program: string # The program.
    ...arguments: string # The program's arguments.
  ] {
    let file = $"/etc/system-services/($service)/node.json"
    if not ($file | path exists) {
      error make --unspanned {msg: $"($service) is not a YugabyteDB node of this machine."}
    }
    let config = open $file
    let node = open $config.endpoints
    let binary = $node.bin | path join $program
    let given = {|flag| $arguments | any {|argument| $argument | str starts-with $"--($flag)" } }
    # The workload's mount namespace carries the mesh resolver.
    let pid = ^${systemd}/bin/systemctl show --property=MainPID --value $"($service).service" | str trim
    let network = [${util-linux}/bin/nsenter --target $pid --mount --net -- $binary]
    match $program {
      "yb-admin" => {
        let masters = if (do $given master_addresses) { [] } else { [$"--master_addresses=($node.masterAddresses | str join ',')"] }
        exec ...$network ...$masters ...$arguments
      }
      "yb-ts-cli" => {
        let server = if (do $given server_address) { [] } else { [$"--server_address=[($node.address)]:9100"] }
        exec ...$network ...$server ...$arguments
      }
      "ysqlsh" | "ysql_dump" | "ysql_dumpall" => {
        let sockets = if ($node.runtime | path exists) { ls --all $node.runtime | get name } else { [] }
        | where {|name| ($name | path basename | str starts-with ".yb.") and ($name | str ends-with ":5433") }
        if ($sockets | is-empty) {
          error make --unspanned {msg: $"The tablet server of ($service) does not run."}
        }
        with-env {PGHOST: ($sockets | first), PGPORT: "5433", PGUSER: "yugabyte"} { exec $binary ...$arguments }
      }
      _ => { exec $binary ...$arguments }
    }
  }
''
