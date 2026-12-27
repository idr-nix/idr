# Makes the rendered documentation self-contained. Option declarations link to
# copies of their source files, and the inputs page to copies of input manuals.

# Pages are rendered into docs/generated, two levels below the book's root.
const from_generated = "../.."
# Relative links into the included directories.
const links = {
  sources: '(?:[^":]*/)?sources/(?<target>(?:project|inputs/[^/"]+)/[^"#?]+)'
  manuals: '(?:[^":]*/)?manuals/(?<target>[^/"]+/(?:book|nixos|nixpkgs)/[^"]*)'
}

def source-url [declaration: string] {
  # An inline module is declared in "<file>, via option <name>".
  let file = $declaration | split row ", via option " | first
  let input = $file | parse --regex '^<(?<name>[^>]+)>/(?<path>.+)$'
  if ($input | is-not-empty) {
    $"($from_generated)/sources/inputs/($input.0.name)/($input.0.path)"
  } else if not ($file | str starts-with "/") {
    $"($from_generated)/sources/project/($file)"
  }
}

# Adds source URLs to the declarations in an options.json file. Whether each
# file is included is decided when the documentation is published.
def "main link" [options: path output: path] {
  let options = open --raw $options | from json
  if ($options | is-empty) { return ($options | to json | save --force $output) }
  $options | transpose name option | each {|entry|
    let declarations = $entry.option.declarations? | default [] | each {|declaration|
      if ($declaration | describe | str starts-with "record") { return $declaration }
      let url = source-url $declaration
      if $url == null { {name: $declaration} } else { {name: $declaration url: $url} }
    }
    {name: $entry.name option: ($entry.option | upsert declarations $declarations)}
  } | transpose --header-row --as-record | to json | save --force $output
}

def anchor [pattern: string] {
  '<a href="' + $pattern + '">(?<text>.*?)</a>'
}

def unlink [pages: list<string> directory: string] {
  for page in $pages {
    let content = open --raw $page
    if ($content | str contains $'($directory)/') {
      $content | str replace --all --regex (anchor ($links | get $directory)) '$text' | save --force $page
    }
  }
}

# Copies a linked source, or reports how its links must change.
def include-source [html: string roots: record target: string] {
  let parts = $target | split row "/"
  let found = if $parts.0 == "project" {
    {root: $roots.project path: ($parts | skip 1)}
  } else {
    {root: ($roots.inputs | get -o $parts.1) path: ($parts | skip 2)}
  }
  let file = if $found.root == null { null } else { $found.root | path join ...$found.path }
  let destination = $html | path join sources $target
  match ($file | default "" | path type) {
    "file" => {
      mkdir ($destination | path dirname)
      cp --preserve [] $file $destination
      null
    }
    # A module directory is imported as its default.nix.
    "dir" if ($file | path join default.nix | path type) == "file" => {
      mkdir $destination
      cp --preserve [] ($file | path join default.nix) $destination
      {target: $target change: "default"}
    }
    _ => {target: $target change: "unlink"}
  }
}

# Copies linked sources and input manuals into a built book, or unlinks them.
def "main publish" [html: path source_roots: path manual_directories: path --sources --manuals] {
  for directory in [sources manuals] {
    if ($html | path join $directory | path exists) {
      error make {msg: $"The book already contains ($directory)/, which is reserved for included files."}
    }
  }
  let pages = glob ($html | path join "**/*.html")
  if $sources {
    let roots = open $source_roots
    let changes = $pages
      | each {|page| open --raw $page | parse --regex $'href="($links.sources)' | get target }
      | flatten | uniq
      | each {|target| include-source $html $roots $target }
      | compact
    for page in $pages {
      let original = open --raw $page
      let content = $changes | reduce --fold $original {|change, content|
        let link = $'sources/($change.target)"'
        if not ($content | str contains $link) { return $content }
        if $change.change == "default" {
          $content | str replace --all $link $'sources/($change.target)/default.nix"'
        } else {
          let target = $change.target | str replace --all --regex '([\\.^$|?*+()\[\]{}])' '\$1'
          $content | str replace --all --regex (anchor ('(?:[^":]*/)?sources/' + $target)) '$text'
        }
      }
      if $content != $original { $content | save --force $page }
    }
  } else {
    unlink $pages sources
  }
  if $manuals {
    for manual in (open $manual_directories | transpose name directory) {
      let destination = $html | path join manuals $manual.name
      mkdir ($destination | path dirname)
      cp --recursive --preserve [] $manual.directory $destination
    }
  } else {
    unlink $pages manuals
  }
}

def main [] { help main }
