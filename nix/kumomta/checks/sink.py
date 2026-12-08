# An SMTP server for the checks: a provider or a mailbox. It stores each
# message as JSON with the user that authenticated for it, and answers as
# the file named by --mode says: accept or defer recipients.
import argparse
import asyncio
import json
import os
import ssl
import threading
import time
import uuid

from aiosmtpd.controller import Controller
from aiosmtpd.smtp import AuthResult, LoginPassword

parser = argparse.ArgumentParser()
parser.add_argument("--host", default="::")
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--store", required=True)
parser.add_argument("--mode", default=None)
parser.add_argument("--users", default=None)
parser.add_argument("--cert", default=None)
parser.add_argument("--key", default=None)
# AUTH without TLS, as on a private network.
parser.add_argument("--plain-auth", action="store_true")
args = parser.parse_args()
os.makedirs(args.store, exist_ok=True)

users = {}
if args.users:
    with open(args.users) as f:
        for line in f:
            name, _, password = line.strip().partition(":")
            users[name] = password


def mode():
    if args.mode and os.path.exists(args.mode):
        with open(args.mode) as f:
            return f.read().strip()
    return "accept"


class Authenticator:
    def __call__(self, server, session, envelope, mechanism, auth_data):
        if isinstance(auth_data, LoginPassword):
            name = auth_data.login.decode()
            if users.get(name) == auth_data.password.decode():
                return AuthResult(success=True, auth_data=name)
        return AuthResult(success=False, handled=False)


class Handler:
    async def handle_RCPT(self, server, session, envelope, address, rcpt_options):
        if mode() == "defer":
            return "451 4.2.0 try again later"
        envelope.rcpt_tos.append(address)
        return "250 OK"

    async def handle_DATA(self, server, session, envelope):
        record = {
            "auth": session.auth_data if isinstance(session.auth_data, str) else None,
            "tls": session.ssl is not None,
            "peer": session.peer[0] if session.peer else None,
            "from": envelope.mail_from,
            "to": envelope.rcpt_tos,
            "data": envelope.content.decode("utf-8", "replace"),
            "time": time.time(),
        }
        path = os.path.join(args.store, f"{time.time():.6f}-{uuid.uuid4().hex}.json")
        with open(path + ".tmp", "w") as f:
            json.dump(record, f)
        os.rename(path + ".tmp", path)
        return "250 2.0.0 stored"


context = None
if args.cert:
    context = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    context.load_cert_chain(args.cert, args.key)

controller = Controller(
    Handler(),
    hostname=args.host,
    port=args.port,
    tls_context=context,
    require_starttls=False,
    authenticator=Authenticator() if users else None,
    auth_required=bool(users),
    auth_require_tls=not args.plain_auth,
)
controller.start()
threading.Event().wait()
