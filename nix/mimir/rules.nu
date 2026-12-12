# Writes the rule files of a ruler's local store, as <tenant>/<namespace>,
# and checks them with a command of the ruler's own tool. The tools take a
# file's name without its extension as its namespace and refuse a namespace
# in two files, so they get the files of one tenant at a time, as
# <namespace>.yaml.
def --wrapped main [
  rules: path # JSON: the text of each file, by tenant and namespace
  out: path # The directory that the ruler reads
  ...lint: string # The command that checks files, which it takes last; none to check nothing
] {
  mkdir $out
  for tenant in (open --raw $rules | from json | transpose name namespaces) {
    let directory = $out | path join $tenant.name
    let checked = $env.PWD | path join checked $tenant.name
    mkdir $directory $checked
    let files = $tenant.namespaces | transpose name text | each {|namespace|
      $namespace.text | save ($directory | path join $namespace.name)
      let file = $checked | path join $"($namespace.name).yaml"
      $namespace.text | save $file
      $file
    }
    if ($lint | is-not-empty) and ($files | is-not-empty) {
      run-external ($lint | first) ...($lint | skip 1) ...$files
    }
  }
}
