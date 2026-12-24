def await-peer [id: string] {
  while (^getent --no-addrconfig ahostsv6 $"($id).mesh" | complete).exit_code != 0 {
    sleep 1sec
  }
}
