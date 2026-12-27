"""Twilio Email test peer. Data and credentials are synthetic."""
import base64
import http.server
import json
from pathlib import Path
import ssl
import sys
import time
from urllib.parse import parse_qs, urlsplit

store = Path("/run/twilio")
records = {}


class API(http.server.BaseHTTPRequestHandler):
    def reply(self, code, data):
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if code in (401, 429):
            self.send_header("Retry-After", "20" if code == 401 else "5")
        self.end_headers()
        self.wfile.write(body)

    def account(self):
        sid, key = base64.b64decode(self.headers["Authorization"].split()[1]).decode().split(":")
        if key != "secret-" + sid:
            return None
        return sid

    def do_POST(self):
        assert self.path == "/v1/Emails"
        assert self.headers.get_content_type() == "application/json"
        sid = self.account()
        msg = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        ident = msg["tags"]["kumo_id"]
        subject = msg["content"]["subject"]
        with (store / "posts").open("a") as log:
            print(json.dumps(dict(at=time.monotonic(), sid=sid, msg=msg)), file=log)
        if not sid or (sid == "primary" and (store / "rotated").exists()):
            return self.reply(401, {})
        if subject == "pause" and not (store / ident).exists():
            (store / ident).touch()
            return self.reply(429, {})
        if subject == "invalid":
            return self.reply(400, {"message": "sensitive-provider-error"})
        if subject == "uncertain":
            return self.reply(500, {})
        operation = "comms_operation_" + ident
        status = "UNDELIVERED" if subject == "notice" else "DELIVERED"
        records[ident] = (sid, dict(tags=msg["tags"], to=msg["to"][0], operationId=operation, status=status))
        if subject == "crash":
            (store / "pending").touch()
            time.sleep(45)
            return
        self.reply(202, {"operationId": operation})

    def do_GET(self):
        url = urlsplit(self.path)
        assert url.path == "/v1/Emails"
        key, value = parse_qs(url.query)["tags"][0].rstrip(";").split(":")
        sid = self.account()
        if not sid:
            return self.reply(401, {})
        rows = [row for account, row in records.values()
                if (account == sid or (account, sid) == ("primary", "rotated")) and row["tags"][key] == value]
        with (store / "gets").open("a") as log:
            print(key, value, len(rows), file=log)
        self.reply(200, {"data": rows, "pagination": {"nextPageToken": None}})


server = http.server.ThreadingHTTPServer(("0.0.0.0", 443), API)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(sys.argv[1])
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
