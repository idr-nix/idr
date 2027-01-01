use idr-nix-strings.nu nix-identifier

def --wrapped main [
  --help (-h) # Display the help message for this command.
  role_name: string # Role name; lowercase and dash-separated is recommended.
  ...copier_args # Additional arguments forwarded to Copier.
] {
  let pattern = "^[a-zA-Z0-9]([a-zA-Z0-9\\-_]*[a-zA-Z0-9])?$"
  if $role_name !~ $pattern {
    error make {msg: $"Role name must match ($pattern)"}
  }
  let data = [
    -d $"name=($role_name)"
    -d $"name_nix=(nix-identifier $role_name)"
  ]

  cd $env.PRJ_ROOT
  exec copier copy --trust $env.IDR_ROLE_TEMPLATE nix/role ...$copier_args ...$data
}
