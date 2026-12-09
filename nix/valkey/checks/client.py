# An application that keeps writing for a while, finding the primary
# through the Sentinels, or following a cluster's redirects, and connecting
# again after each failure. It records which writes the service
# acknowledged, for the check to compare with what the service kept.
import argparse
import json
import time

from valkey.cluster import ValkeyCluster
from valkey.sentinel import Sentinel

parser = argparse.ArgumentParser()
parser.add_argument("--host", required=True)
parser.add_argument("--port", type=int, required=True)
parser.add_argument("--primary", help="The Sentinels' name of the primary; a cluster without it.")
parser.add_argument("--user", required=True)
parser.add_argument("--password-file", required=True)
parser.add_argument("--prefix", required=True)
parser.add_argument("--seconds", type=float, required=True)
parser.add_argument("--out", required=True)
args = parser.parse_args()

with open(args.password_file) as f:
    password = f.read().strip()

# The Sentinels answer anyone, and the application's user too, which some
# libraries log in as there; the primary wants that user.
sentinel = Sentinel([(args.host, args.port)], socket_timeout=1, sentinel_kwargs={"socket_timeout": 1, "username": args.user, "password": password})


def connect():
    if not args.primary:
        return ValkeyCluster(host=args.host, port=args.port, socket_timeout=1, socket_connect_timeout=1, username=args.user, password=password)
    client = sentinel.master_for(args.primary, socket_timeout=1, socket_connect_timeout=1, username=args.user, password=password)
    if client.execute_command("ROLE")[0] != b"master":
        client.close()
        raise RuntimeError("the Sentinels' primary is no longer one")
    return client


acknowledged = []
failures = 0
client = None
end = time.time() + args.seconds
i = 0
while time.time() < end:
    key = f"{args.prefix}{i}"
    try:
        if client is None:
            client = connect()
        client.set(key, str(i))
        acknowledged.append(key)
        i += 1
    except Exception:  # noqa: BLE001
        failures += 1
        client = None
        time.sleep(0.2)
    time.sleep(0.02)

with open(args.out, "w") as f:
    json.dump({"acknowledged": acknowledged, "failures": failures}, f)
