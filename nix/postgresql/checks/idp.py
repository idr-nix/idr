# A simulated OAuth provider for the OAuth check: OpenID discovery, a JWKS,
# the device authorization grant, and RFC 9068 JWT access tokens. A control
# endpoint approves a pending device code with the claims that a test wants,
# also wrong ones, and another one rotates the signing key.
import base64
import json
import secrets
import socket
import ssl
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa

issuer = sys.argv[1]
port = int(sys.argv[2])
certificate, key = sys.argv[3], sys.argv[4]

keys = []


def new_key():
    private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    kid = secrets.token_hex(8)
    keys.insert(0, (kid, private))
    del keys[2:]


new_key()
pending = {}


def jwk(kid, private):
    numbers = private.public_key().public_numbers()

    def b64(n):
        raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()

    return {"kty": "RSA", "kid": kid, "use": "sig", "alg": "RS256", "n": b64(numbers.n), "e": b64(numbers.e)}


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "max-age=5")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def form(self):
        length = int(self.headers.get("Content-Length", 0))
        return dict(urllib.parse.parse_qsl(self.rfile.read(length).decode()))

    def do_GET(self):
        path = urllib.parse.urlparse(self.path)
        if path.path == "/.well-known/openid-configuration":
            self.answer(200, {
                "issuer": issuer,
                "token_endpoint": issuer + "/token",
                "device_authorization_endpoint": issuer + "/device",
                "jwks_uri": issuer + "/jwks",
                "grant_types_supported": ["urn:ietf:params:oauth:grant-type:device_code"],
                "response_types_supported": ["code"],
                "subject_types_supported": ["public"],
                "id_token_signing_alg_values_supported": ["RS256"],
            })
        elif path.path == "/jwks":
            self.answer(200, {"keys": [jwk(kid, private) for kid, private in keys]})
        elif path.path == "/pending":
            self.answer(200, sorted(code["user_code"] for code in pending.values() if not code.get("claims")))
        else:
            self.answer(404, {"error": "not_found"})

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        fields = self.form()
        if path == "/device":
            device = secrets.token_hex(16)
            user = secrets.token_hex(4).upper()
            pending[device] = {"user_code": user, "scope": fields.get("scope", "")}
            self.answer(200, {
                "device_code": device,
                "user_code": user,
                "verification_uri": issuer + "/verify",
                "expires_in": 300,
                "interval": 1,
            })
        elif path == "/token":
            code = pending.get(fields.get("device_code"))
            if code is None:
                self.answer(400, {"error": "expired_token"})
            elif not code.get("claims"):
                self.answer(400, {"error": "authorization_pending"})
            else:
                claims = code["claims"]
                header = claims.pop("_header", {"typ": "at+jwt"})
                kid = claims.pop("_kid", keys[0][0])
                signer = dict(keys).get(kid, keys[0][1])
                token = jwt.encode(claims, signer, algorithm="RS256", headers=header | {"kid": kid})
                del pending[fields["device_code"]]
                self.answer(200, {"access_token": token, "token_type": "Bearer", "expires_in": 300})
        elif path == "/approve":
            # Test control: the claims of the token for a pending user code.
            claims = json.loads(fields["claims"])
            now = int(time.time())
            claims = {"iss": issuer, "iat": now, "nbf": now, "exp": now + 300, "jti": secrets.token_hex(8)} | claims
            claims = {k: v for k, v in claims.items() if v is not None}
            for code in pending.values():
                if code["user_code"] == fields["user_code"]:
                    code["claims"] = claims
            self.answer(200, {})
        elif path == "/rotate":
            new_key()
            self.answer(200, {"kid": keys[0][0]})
        else:
            self.answer(404, {"error": "not_found"})

    def log_message(self, format, *args):
        sys.stderr.write("idp: " + format % args + "\n")


class Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6


server = Server(("::", port), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(certificate, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
