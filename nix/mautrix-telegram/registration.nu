# Has the bridge read its settings and generate their registration. The bridge
# picks random tokens and a random sender, which would change with every build:
# the homeserver's machine adds the tokens, and the sender is given.
def main [bridge: path, settings: path, domain: string, sender: string, output: path] {
  # The bridge writes the tokens it picks back into its settings.
  open --raw $settings | save config.yaml
  let run = ^$bridge --generate-registration --config config.yaml --registration registration.yaml | complete
  # The bridge replaces a value of the wrong type by its default.
  if $run.exit_code != 0 or $run.stderr =~ "Ignoring " {
    error make --unspanned {msg: $"mautrix-telegram refuses its settings: ($run.stdout)($run.stderr)"}
  }
  let registration = open registration.yaml
  # The homeserver leaves the sender's messages out of what it sends the
  # bridge, so it is neither the bot nor a Telegram user.
  if ($registration.namespaces.users | any {|users| $"@($sender):($domain)" =~ $users.regex }) {
    error make --unspanned {msg: $"idr.mautrix-telegram.senderLocalpart ($sender) is the name of the bridge's bot or matches its username_template."}
  }
  $registration
  | reject as_token hs_token
  | merge {sender_localpart: $sender}
  | to json
  | save $output
}
