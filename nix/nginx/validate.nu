# The sandbox lacks the service's addresses, privileged ports, runtime
# files and DNS view. The service runs the same test without exceptions.
def --wrapped main [nginx: path, ...args: string] {
  let result = run-external $nginx ...$args | complete
  if $result.exit_code == 0 { return }
  let failure = $result.stderr | lines | where { $in =~ '\[emerg\]' } | str join "\n"
  if ($failure =~ 'host not found in (upstream|resolver)'
      or $failure =~ 'bind\(\) to (?!unix:/nix/store/).* failed \((2|13|99):'
      or ($failure =~ 'No such file or directory' and $failure =~ '"/(?!nix/store/)')) {
    print --stderr $"Deferring nginx -t until runtime. ($failure)"
    return
  }
  print --stderr --no-newline $result.stderr
  exit $result.exit_code
}
