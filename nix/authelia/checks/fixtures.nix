# Synthetic credentials for Authelia's checks, made while building: a test
# CA with certificates for *.example.test and ldap.example.test, users and
# their passwords, and OpenID Connect keys and client secrets. They protect
# nothing but test data.
{pkgs}:
pkgs.runCommand "authelia-test-fixtures" {nativeBuildInputs = [pkgs.openssl pkgs.authelia];} ''
  mkdir "$out"
  cd "$out"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=authelia-test-ca \
    -keyout ca.key -out ca.pem 2> /dev/null
  issue() {
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$1.key" -out "$1.csr" 2> /dev/null
    openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 3650 \
      -extfile <(printf 'subjectAltName=%s' "$3") -out "$1.crt" 2> /dev/null
    cat "$1.crt" "$1.key" > "$1.pem"
    rm "$1.csr"
  }
  issue wildcard example.test 'DNS:*.example.test,DNS:example.test'
  issue ldap ldap.example.test 'DNS:ldap.example.test'
  rm ca.key

  digest() {
    authelia crypto hash generate "$1" --password "$2" | sed -n 's/^Digest: //p'
  }
  user() {
    printf '  %s:\n    displayname: %s\n    email: %s@example.test\n    groups: [%s]\n    password: "%s"\n' \
      "$1" "$1" "$1" "$2" "$(digest argon2 "$3")"
  }
  {
    echo users:
    user alice admins alice-password
    user bob staff bob-password
    user carol "" carol-password
  } > users.yml
  # After a deployment that changes bob's password.
  {
    echo users:
    user alice admins alice-password
    user bob staff bob-new-password
    user carol "" carol-password
  } > users-rotated.yml

  printf 'synthetic-storage-key-0123456789abcdef' > storage-key
  printf 'synthetic-storage-key-rotated-0123456789' > storage-key-rotated
  printf 'synthetic-session-secret-0123456789abcdefghijklmnopqrstuvwxyz' > session-secret
  printf 'authelia-ldap-password' > ldap-password
  printf 'synthetic-postgres-password' > postgres-password
  printf 'synthetic-redis-password' > redis-password
  printf 'synthetic-oidc-hmac-0123456789abcdefghijklmnopqrstuvwxyz' > oidc-hmac
  openssl genrsa -out oidc-jwk.pem 2048 2> /dev/null
  # Each client's secret, and its digest that Authelia keeps.
  for client in agentgateway tester; do
    printf 'synthetic-%s-client-secret' "$client" > "$client-client-secret"
    digest pbkdf2 "synthetic-$client-client-secret" > "$client-client-digest"
  done
  # agentgateway's cookie key: 64 hexadecimal characters.
  printf '%064x' 42 > agentgateway-cookie
''
