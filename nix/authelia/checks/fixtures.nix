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
  # The users' password hashes, and bob's after a deployment that changes
  # it.
  for user in alice bob carol; do
    digest argon2 "$user-password" | tr -d '\n' > "$user-hash"
  done
  digest argon2 bob-new-password | tr -d '\n' > bob-hash-rotated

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
