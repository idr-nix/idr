# Only the verifier of a fresh, random credential may be published.
# Reject a change in the CLI's output before writing either field.
rec {
  digest = "[$]pbkdf2-sha512[$][1-9][0-9]*[$][A-Za-z0-9./]{22}[$][A-Za-z0-9./]{86}";
  generate = ''
    let generated = (^authelia crypto hash generate pbkdf2 --variant sha512 --random --random.length 72 --random.charset rfc3986 | complete)
    let pair = ($generated.stdout | parse -r '\ARandom Password: (?<secret>[A-Za-z0-9._~-]{72})\r?\nDigest: (?<digest>${digest})\r?\n?\z')
    if $generated.exit_code != 0 or ($pair | length) != 1 {
      error make --unspanned {msg: "Authelia did not return an OIDC client credential and PBKDF2 digest."}
    }
    $pair.0.secret | save --raw $env.out
    $pair.0.digest | save --raw $env.publicOut
  '';
}
