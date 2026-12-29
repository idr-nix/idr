"""The VM's unprivileged application holds a transaction across upstream rotation."""

import socket
import sys
import time
from pathlib import Path

directory = Path("/run/cashier")
password = Path(sys.argv[2]).read_bytes().rstrip(b"\r\n")
login = b"*2\r\n$4\r\nAUTH\r\n$%d\r\n%s\r\n" % (len(password), password)
while True:
    try:
        client = socket.socket(socket.AF_UNIX)
        client.settimeout(5)
        client.connect(sys.argv[1])
        client.sendall(login + b"PING\r\n")
        reply = client.makefile("rb")
        if reply.readline() == b"+OK\r\n" and reply.readline() == b"+PONG\r\n":
            break
    except OSError:
        pass
    client.close()
    time.sleep(0.5)

client.sendall(b"MULTI\r\nGET orders:1\r\n")
assert reply.readline() == b"+OK\r\n"
assert reply.readline() == b"+QUEUED\r\n"
(directory / "ready").touch()
while not (directory / "finish").exists():
    time.sleep(0.1)
client.sendall(b"EXEC\r\n")
assert reply.readline() == b"*1\r\n"
assert reply.readline() == b"$5\r\n"
assert reply.readline() == b"first\r\n"
(directory / "committed").touch()
while True:
    time.sleep(10)
