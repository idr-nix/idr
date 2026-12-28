# XmlSerializer names the items of an array after their class.
const item_types = {
  CastReceiverApplications: "CastReceiverApplication"
  ContentTypes: "NameValuePair"
  MetadataOptions: "MetadataOptions"
  PathSubstitutions: "PathSubstitution"
  PluginRepositories: "RepositoryInfo"
}

# `from xml` drops namespace prefixes. Without xsi:nil, Jellyfin fails to
# parse an empty number.
def restore-prefixes []: any -> any {
  let node = $in
  if $node.tag == null { return $node }
  {
    tag: $node.tag
    attributes: ($node.attributes | items {|name, value|
      [(if $name in ["nil" "type"] { $"xsi:($name)" } else { $name }) $value]
    } | into record)
    content: ($node.content | each {|child| $child | restore-prefixes })
  }
}

def load-xml [file: string, root: string]: nothing -> list<any> {
  if not ($file | path exists) { return [] }
  # The parser's own error may quote the file, which can hold a password.
  let document = try {
    open --raw $file | decode utf-8 | from xml
  } catch {
    error make --unspanned {msg: $"($file) is not valid XML"}
  }
  if $document.tag != $root {
    error make --unspanned {msg: $"($file) has no ($root) element at its root"}
  }
  $document | restore-prefixes | get content
}

# Without --indent, which could put whitespace into empty values.
def store-xml [file: string, root: string]: list<any> -> nothing {
  let children = $in
  {
    tag: $root
    attributes: {
      "xmlns:xsi": "http://www.w3.org/2001/XMLSchema-instance"
      "xmlns:xsd": "http://www.w3.org/2001/XMLSchema"
    }
    content: $children
  } | to xml | save --raw --force $"($file).tmp"
  mv --force $"($file).tmp" $file
}

def to-content [tag: string, previous: list<any>]: any -> list<any> {
  let value = $in
  match ($value | describe --detailed | get type) {
    "record" => { $previous | set-fields $value }
    "list" | "table" => {
      $value | each {|item|
        let type = match ($item | describe --detailed | get type) {
          "string" => "string"
          "int" => "int"
          "record" => { $item_types | get $tag }
          _ => { error make --unspanned {msg: $"($tag) has items of an unsupported type"} }
        }
        {tag: $type, attributes: {}, content: ($item | to-content $type [])}
      }
    }
    _ => [{tag: null, attributes: null, content: ($value | into string)}]
  }
}

# Sets the given fields among an element's children and keeps the others.
def set-fields [fields: record]: list<any> -> list<any> {
  let children = $in
  let changed = $fields | items {|tag, value|
    let previous = $children | where tag == $tag | get --optional 0.content | default []
    {tag: $tag, attributes: {}, content: ($value | to-content $tag $previous)}
  }
  ($children | where tag not-in ($fields | columns)) ++ $changed
}

def field-text [tag: string]: list<any> -> string {
  $in | where tag == $tag | get --optional 0.content.0.content | default "" | into string | str trim
}

# Jellyfin's SQLite does not sync each commit by default. On shared storage, a
# machine that fails would take the latest commits with it.
def sync-commits []: list<any> -> list<any> {
  let database = $in
  if ($database | field-text "DatabaseType" | str downcase) not-in ["" "jellyfin-sqlite"] { return $database }
  let custom = $database | where tag == "CustomProviderOptions" | get --optional 0.content | default []
  let options = $custom | where tag == "Options" | get --optional 0.content | default []
  if ($options | any {|option| ($option.content | field-text "Key" | str downcase) == "syncmode" }) { return $database }

  let full = {tag: "CustomDatabaseOption", attributes: {}, content: ([] | set-fields {Key: "syncmode", Value: "2"})}
  let provider = ($custom | where tag != "Options") ++ [{tag: "Options", attributes: {}, content: ($options ++ [$full])}]
  let defaults = if ($database | is-empty) {
    [] | set-fields {DatabaseType: "Jellyfin-SQLite", LockingBehavior: "NoLock"}
  } else {
    $database | where tag != "CustomProviderOptions"
  }
  $defaults ++ [{tag: "CustomProviderOptions", attributes: {}, content: $provider}]
}

def main [] {
  let input = open --raw ($env.RUNTIME_DIRECTORY | path join "settings.json") | decode utf-8 | from json
  let directory = $state | path join "config"
  mkdir $directory
  let system_file = $directory | path join "system.xml"
  let network_file = $directory | path join "network.xml"
  let encoding_file = $directory | path join "encoding.xml"

  let system = load-xml $system_file "ServerConfiguration"
  let complete = ($system | field-text "IsStartupWizardCompleted") in ["true" "1"]

  let certificate = $env.CREDENTIALS_DIRECTORY | path join "certificate"
  let declared = $input.settings.network
    | merge {InternalHttpPort: $input.port, EnableIPv4: true}
    | merge (if ($certificate | path exists) { {CertificatePath: $certificate} } else { {} })
  let listener = if not $complete {
    # The setup endpoints need no login. An ignored loopback interface would
    # make Jellyfin listen on every address.
    {
      AutoDiscovery: false
      EnableIPv6: false
      IgnoreVirtualInterfaces: false
      LocalNetworkAddresses: ["127.0.0.1"]
      RequireHttps: false
    }
  } else if ($declared.LocalNetworkAddresses | is-empty) {
    {}
  } else {
    {LocalNetworkAddresses: ($declared.LocalNetworkAddresses ++ ["127.0.0.1"] | uniq)}
  }
  let network = load-xml $network_file "NetworkConfiguration" | set-fields ($declared | merge $listener)
  # Jellyfin falls back to its default ports when both are equal.
  if ($network | field-text "InternalHttpsPort") == ($input.port | into string) {
    error make --unspanned {msg: $"InternalHttpsPort in ($network_file) equals the HTTP port"}
  }
  let encoding = load-xml $encoding_file "EncodingOptions" | set-fields $input.settings.encoding

  if $shared {
    let database_file = $directory | path join "database.xml"
    load-xml $database_file "DatabaseConfigurationOptions"
      | sync-commits
      | store-xml $database_file "DatabaseConfigurationOptions"
  }
  $network | store-xml $network_file "NetworkConfiguration"
  $encoding | store-xml $encoding_file "EncodingOptions"
  $system | set-fields $input.settings.system | store-xml $system_file "ServerConfiguration"
  (if $complete { "serve" } else { "bootstrap" })
    | save --raw --force ($env.RUNTIME_DIRECTORY | path join "jellyfin-phase")
}
