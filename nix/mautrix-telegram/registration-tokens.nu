# Adds the tokens to the bridge's registration, on the homeserver's machine.
def main [registration: path, bridge: string] {
  let tokens = {as_token: $env.AS_TOKEN, hs_token: $env.HS_TOKEN}
    | update cells {|token| $token | str trim --right --char "\n" }
  if ($tokens | values | any {|token| $token !~ '^[A-Za-z0-9._~+/=-]+$' }) {
    error make --unspanned {msg: $"The tokens of the Telegram bridge ($bridge) can hold letters, digits and ._~+/=- only."}
  }
  open $registration | merge $tokens | to json
}
