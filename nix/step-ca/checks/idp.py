# The OpenID discovery document and the keys of a simulated identity
# provider, over HTTPS: the step-ca check signs its ID tokens itself.
import json
import socket
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

issuer, jwks, certificate, key = sys.argv[1:5]
documents = {
    "/.well-known/openid-configuration": {
        "issuer": issuer,
        "jwks_uri": issuer + "/jwks.json",
        "authorization_endpoint": issuer + "/authorize",
        "token_endpoint": issuer + "/token",
        "id_token_signing_alg_values_supported": ["RS256"],
    },
    "/jwks.json": {"keys": [json.load(open(jwks))]},
}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps(documents.get(self.path, {})).encode()
        self.send_response(200 if self.path in documents else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6


server = Server(("::", 443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(certificate, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
