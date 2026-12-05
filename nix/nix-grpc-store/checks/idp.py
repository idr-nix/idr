# An OpenID provider for the checks: discovery, signing keys, the
# authorization code flow with PKCE and the device authorization grant, each
# approved at once, the client credentials grant of every client whose secret
# is its ID followed by "-secret", and a /mint endpoint through which a check
# asks for a token with exactly the claims that it tests. Its keys are made
# at start; a POST to /rotate replaces the signing key, keeping the old one
# listed.
import base64
import hashlib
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

ISSUER = sys.argv[1]
LISTEN = int(sys.argv[2])
CERT, KEY = sys.argv[3], sys.argv[4]

keys = []


def new_key():
    private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    kid = secrets.token_hex(8)
    keys.insert(0, (kid, private))


new_key()


def b64(n):
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def jwks():
    listed = []
    for kid, private in keys:
        numbers = private.public_key().public_numbers()
        listed.append({"kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid, "n": b64(numbers.n), "e": b64(numbers.e)})
    return {"keys": listed}


def sign(claims):
    now = int(time.time())
    body = {"iss": ISSUER, "iat": now, "exp": now + 300, "jti": secrets.token_hex(8)}
    body.update(claims)
    kid, private = keys[0]
    return jwt.encode(body, private, algorithm="RS256", headers={"kid": kid})


codes = {}
devices = {}


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, body, headers=None):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def form(self):
        length = int(self.headers.get("content-length", "0"))
        raw = self.rfile.read(length).decode()
        if self.headers.get("content-type", "").startswith("application/json"):
            return json.loads(raw or "{}")
        return {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}

    def tokens(self, client, audience, subject, nonce=None):
        claims = {"sub": subject, "client_id": client, "aud": audience or client, "groups": ["developers"], "amr": ["pwd", "mfa"]}
        # The ID token names the nonce of the login that asked for it.
        identity = dict(claims, aud=client, **({"nonce": nonce} if nonce else {}))
        return {
            "access_token": sign(claims),
            "id_token": sign(identity),
            "token_type": "Bearer",
            "expires_in": 300,
        }

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        query = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        if url.path == "/.well-known/openid-configuration":
            return self.answer(200, {
                "issuer": ISSUER,
                "jwks_uri": ISSUER + "/jwks",
                "authorization_endpoint": ISSUER + "/authorize",
                "token_endpoint": ISSUER + "/token",
                "device_authorization_endpoint": ISSUER + "/device",
            })
        if url.path == "/jwks":
            return self.answer(200, jwks())
        if url.path == "/authorize":
            # Approved at once, for the user "alice".
            if query.get("code_challenge_method") != "S256":
                return self.answer(400, {"error": "invalid_request"})
            code = secrets.token_hex(8)
            codes[code] = query
            target = query["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": query.get("state", "")})
            self.send_response(302)
            self.send_header("location", target)
            self.end_headers()
            return
        self.answer(404, {"error": "not found"})

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        data = self.form()
        if url.path == "/mint":
            return self.answer(200, {"token": sign(data)})
        if url.path == "/rotate":
            new_key()
            return self.answer(200, {"kid": keys[0][0]})
        if url.path == "/device":
            code = secrets.token_hex(8)
            devices[code] = data
            return self.answer(200, {
                "device_code": code,
                "user_code": "ABCD-EFGH",
                "verification_uri": ISSUER + "/activate",
                "expires_in": 300,
                "interval": 1,
            })
        if url.path == "/token":
            grant = data.get("grant_type")
            if grant == "authorization_code":
                asked = codes.pop(data.get("code", ""), None)
                if asked is None:
                    return self.answer(400, {"error": "invalid_grant"})
                verifier = data.get("code_verifier", "")
                challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
                if challenge != asked.get("code_challenge") or data.get("client_id") != asked.get("client_id"):
                    return self.answer(400, {"error": "invalid_grant"})
                return self.answer(200, self.tokens(asked["client_id"], asked.get("audience"), "alice", asked.get("nonce")))
            if grant == "urn:ietf:params:oauth:grant-type:device_code":
                asked = devices.pop(data.get("device_code", ""), None)
                if asked is None:
                    return self.answer(400, {"error": "invalid_grant"})
                return self.answer(200, self.tokens(asked.get("client_id"), asked.get("audience"), "bob"))
            if grant == "client_credentials":
                # HTTP Basic, with the form-encoded ID and secret.
                scheme, _, encoded = self.headers.get("authorization", "").partition(" ")
                client, _, secret = base64.b64decode(encoded or "").decode().partition(":") if scheme == "Basic" else ("", "", "")
                client, secret = urllib.parse.unquote_plus(client), urllib.parse.unquote_plus(secret)
                if not client or secret != client + "-secret":
                    return self.answer(401, {"error": "invalid_client"})
                return self.answer(200, self.tokens(client, data.get("audience"), client))
            return self.answer(400, {"error": "unsupported_grant_type"})
        self.answer(404, {"error": "not found"})

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6


server = Server(("::", LISTEN), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
