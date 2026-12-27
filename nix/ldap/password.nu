# slapd compares whole digests, so a hash that lost its end never matches.
def password-line [hash: string] {
  let value = if ($hash | str starts-with '$') { '{CRYPT}' + $hash } else { $hash }
  let valid = [
    # The methods that nixpkgs builds libxcrypt with.
    '(?i:\{CRYPT\})\$(y|gy|sm3y|7)\$\S+\$[./0-9A-Za-z]{43}'
    '(?i:\{CRYPT\})\$2[aby]\$[0-9]{2}\$[./0-9A-Za-z]{53}'
    '(?i:\{CRYPT\})\$6\$(rounds=[0-9]+\$)?[^$:\s]{0,16}\$[./0-9A-Za-z]{86}'
    # OpenLDAP writes digests of 32 bytes, and also reads those of other tools
    # with 16, 24, 48 or 64.
    '(?i:\{ARGON2\})\$argon2id?\$v=19\$m=[0-9]+,t=[0-9]+,p=[0-9]+\$[A-Za-z0-9+/]{11,}\$([A-Za-z0-9+/]{22}|[A-Za-z0-9+/]{32}|[A-Za-z0-9+/]{43}|[A-Za-z0-9+/]{64}|[A-Za-z0-9+/]{86})'
    '(?i:\{SHA\})[A-Za-z0-9+/]{27}='
    '(?i:\{MD5\})[A-Za-z0-9+/]{22}=='
    # A salt of four bytes or more follows the digest.
    '(?i:\{SSHA\})([A-Za-z0-9+/]{4}){8,}([A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?'
    '(?i:\{SMD5\})([A-Za-z0-9+/]{4}){6,}([A-Za-z0-9+/]{3}=|[A-Za-z0-9+/]{4}|[A-Za-z0-9+/]{6}==)'
  ] | any {|format| $value =~ $'^($format)$' }
  if not $valid { error make {msg: 'Expected an LDAP password hash'} }
  $"userPassword:: ($value | encode base64)"
}
