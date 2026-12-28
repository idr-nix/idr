let value = $env.TOKEN | str replace --regex '\r?\n$' ''
if $value !~ '^(tk_)?[-_a-zA-Z0-9]{29}$' {
  error make {msg: "Expected an ntfy access token or 29 generated token characters"}
}
let token = if ($value | str length) == 29 { 'tk_' + $value } else { $value }
$token | save $env.out
