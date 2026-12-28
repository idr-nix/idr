def main [template: path, directory: path, --validate] {
    let lines = open --raw $template | from json | transpose key value | each {|setting|
        let key = $setting.key
        let value = if $setting.value != null {
            $setting.value
        } else if $validate {
            "validation-only"
        } else {
            let path = $env.CREDENTIALS_DIRECTORY | path join $key
            if $key =~ '^(lua-.+-script|bind(-.+)?-config)$' {
                $path
            } else {
                open --raw $path | decode utf-8 | str replace --regex '\r?\n\z' ''
            }
        }
        # pdns.conf has no quoting. It trims whitespace, reads comments and
        # continuations and recognizes += anywhere on the line.
        if ($value =~ '^[[:space:]]|[[:space:]]$|[\x00\r\n]|[[:space:]]#|\\$|\+=') or ($setting.value == null and $value == "") {
            error make {msg: $"PowerDNS cannot represent the value of ($key) in pdns.conf"}
        }
        $"($key)=($value)"
    }
    $lines | str join (char newline) | save --force ($directory | path join pdns.conf)
}
