# Writes settings with their secrets: the template is JSON in which an object
# with the one field `@idr-secret@` names a credential of the unit, and takes
# that file's content without trailing newlines.
def fill [credentials: string]: any -> any {
  let value = $in
  match ($value | describe --detailed | get type) {
    "record" => {
      if ($value | columns) == ["@idr-secret@"] {
        open --raw ($credentials | path join ($value | get "@idr-secret@")) | decode utf-8 | str trim --right --char "\n"
      } else {
        $value | items {|key, inner| [$key ($inner | fill $credentials)] } | into record
      }
    }
    "list" => { $value | each --keep-empty {|inner| $inner | fill $credentials } }
    _ => $value
  }
}

def main [template: path, output: path] {
  # systemd sets the variable only for a unit with credentials, and a template
  # without secrets reads none.
  open --raw $template | from json | fill ($env.CREDENTIALS_DIRECTORY? | default "") | to json --raw | save --force $output
}
