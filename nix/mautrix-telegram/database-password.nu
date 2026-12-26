# Inserts the password after the user name of the database's URL.
def main [settings: path, password: path] {
  let password = open --raw $password | decode utf-8 | str trim --right --char "\n" | url encode --all
  open --raw $settings
  | from json
  | update database.uri {|config| $config.database.uri | str replace "@" $":($password)@" }
  | to json --raw
  | save --force $settings
}
