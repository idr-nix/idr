def password-line [hash: string] {
  let value = if ($hash | str starts-with '$') { '{CRYPT}' + $hash } else { $hash }
  let valid = (
    $value =~ '(?i)^\{CRYPT\}\$[^$\s]+\$\S+$'
    or $value =~ '(?i)^\{ARGON2\}\$argon2(id|i|d)\$\S+$'
    or $value =~ '(?i)^\{S?(SHA|MD5)\}[a-z0-9+/]+=*$'
  )
  if not $valid { error make {msg: 'Expected an LDAP password hash'} }
  $"userPassword:: ($value | encode base64)"
}
