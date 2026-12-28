# Writes Rspamd's local configuration directory from a JSON template in which an
# object with the one field `@idr-secret@` names the file of a secret.

# UCL expands variables, and Jinja templates, before or while it reads a
# string. JSON escapes keep a secret literal.
def literal []: string -> string {
  $in | to json --raw | str replace --all '$' '\u0024' | str replace --all '{' '\u007b'
}

def render []: any -> string {
  let value = $in
  match ($value | describe --detailed | get type) {
    "record" => {
      if ($value | columns) == ["@idr-secret@"] {
        open --raw ($value | get "@idr-secret@") | decode utf-8 | str trim --right --char "\n" | literal
      } else {
        let fields = $value | items {|key, inner| $"($key | to json --raw):($inner | render)" }
        "{" + ($fields | str join ",") + "}"
      }
    }
    "list" => {
      let elements = $value | each {|inner| $inner | render }
      "[" + ($elements | str join ",") + "]"
    }
    _ => ($value | to json --raw)
  }
}

def main [template: path, directory: path] {
  let content = open --raw $template | from json
  rm --recursive --force $directory
  for folder in ["local.d" "override.d"] {
    let target = $directory | path join $folder
    mkdir $target
    for file in ($content | get $folder | transpose name settings) {
      # Rspamd includes the file inside a section, which the closing brace of
      # an enclosing object would end.
      $file.settings
      | items {|key, value| $"($key | to json --raw): ($value | render);\n" }
      | str join
      | save --force ($target | path join $file.name)
    }
  }
  for file in ($content.files | transpose name source) {
    let target = $directory | path join $file.name
    mkdir ($target | path dirname)
    cp $file.source $target
  }
}
